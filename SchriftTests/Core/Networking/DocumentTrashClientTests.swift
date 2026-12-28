import XCTest

@testable import SchriftCore

/// The three routes Recently deleted and Duplicate are built on: the trash list, a restore, and
/// the copy. Alphabetic hex ids on purpose: an all-digit UUID passes even when the endpoint
/// forgets `.lowercased()`, and the backend requires the lowercase form.
final class DocumentTrashClientTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEFFFF0000")!
    private let rowID = "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b"
    private let copyID = "bbbbbbbb-cccc-4ddd-8eee-ffff00001111"

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
    }

    private func trashRow(id: String, deletedAt: String?) -> String {
        let deleted = deletedAt.map { "\"deleted_at\": \"\($0)\"," } ?? ""
        return """
            {
                "id": "\(id)",
                "title": "Old plan",
                "abilities": {},
                "link_reach": "restricted",
                "link_role": "reader",
                \(deleted)
                "created_at": "2026-01-15T10:30:00Z",
                "depth": 1,
                "numchild": 0,
                "path": "0001",
                "updated_at": "2026-01-15T10:30:00Z",
                "user_role": "owner"
            }
            """
    }

    private func page(_ rows: [String], next: String?) -> Data {
        """
        {"count": \(rows.count), "next": \(next.map { "\"\($0)\"" } ?? "null"), "previous": null,
         "results": [\(rows.joined(separator: ","))]}
        """.data(using: .utf8)!
    }

    /// The copy's own response: a fresh instance the list projection never annotated, so no
    /// `is_favorite`.
    private var copyResponse: Data {
        """
        {
            "id": "\(copyID)",
            "title": "Old plan (copy)",
            "abilities": {},
            "link_reach": "restricted",
            "link_role": "reader",
            "created_at": "2026-01-15T10:30:00Z",
            "depth": 1,
            "numchild": 0,
            "path": "0002",
            "updated_at": "2026-01-15T10:30:00Z",
            "user_role": "owner"
        }
        """.data(using: .utf8)!
    }

    func testTrashbinListsTheFirstFullPageAtItsOwnPath() async throws {
        let body = page([trashRow(id: rowID, deletedAt: nil)], next: nil)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let documents = try await makeClient().deletedDocuments()

        XCTAssertEqual(documents.map(\.id), [UUID(uuidString: rowID.uppercased())])
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/trashbin/?page_size=200")
    }

    /// `deleted_at` is what the row's date line and its days left are computed from.
    func testATrashRowDecodesItsDeletionDate() async throws {
        let body = page([trashRow(id: rowID, deletedAt: "2026-07-11T15:04:00Z")], next: nil)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let documents = try await makeClient().deletedDocuments()

        let expected = try Date("2026-07-11T15:04:00Z", strategy: .iso8601)
        XCTAssertEqual(documents.first?.deletedAt, expected)
    }

    /// The other document routes never send the key, and a cached row predates it.
    func testADocumentWithoutADeletionDateDecodesToNil() async throws {
        let body = page([trashRow(id: rowID, deletedAt: nil)], next: nil)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let documents = try await makeClient().deletedDocuments()

        XCTAssertNil(documents.first?.deletedAt)
    }

    func testRestorePostsToTheLowercasedRestorePathWithNoBody() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Data(#"{"detail":"ok"}"#.utf8), error: nil)
        }

        try await makeClient().restoreDocument(documentID: documentID)

        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000/restore/")
        XCTAssertNil(MockURLProtocol.lastRequest.flatMap(bodyData(from:)))
    }

    func testDuplicatePostsTheDescendantsFlagToTheLowercasedDuplicatePath() async throws {
        let body = copyResponse
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 201, headers: [:], body: body, error: nil) }

        _ = try await makeClient().duplicateDocument(documentID: documentID, withDescendants: true)

        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000/duplicate/")
        let json = try XCTUnwrap(
            MockURLProtocol.lastRequest.flatMap(bodyData(from:))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(json["with_descendants"] as? Bool, true)
        XCTAssertEqual(json["with_accesses"] as? Bool, false)
    }

    /// A request that is only the page itself says so: the server copies sub-pages only on `true`.
    func testDuplicateAsksForThePageAloneWhenTheSubpagesAreRefused() async throws {
        let body = copyResponse
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 201, headers: [:], body: body, error: nil) }

        _ = try await makeClient().duplicateDocument(documentID: documentID, withDescendants: false)

        let json = try XCTUnwrap(
            MockURLProtocol.lastRequest.flatMap(bodyData(from:))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(json["with_descendants"] as? Bool, false)
    }

    /// The copy decodes without `is_favorite`, and its title already ends in "(copy)": the app
    /// must not append anything.
    func testTheCopysResponseDecodesWithoutAFavoriteFlag() async throws {
        let body = copyResponse
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 201, headers: [:], body: body, error: nil) }

        let copy = try await makeClient().duplicateDocument(documentID: documentID, withDescendants: false)

        XCTAssertEqual(copy.id, UUID(uuidString: copyID.uppercased()))
        XCTAssertEqual(copy.title, "Old plan (copy)")
        XCTAssertFalse(copy.isFavorite)
    }
}
