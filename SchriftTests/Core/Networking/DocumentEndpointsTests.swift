import XCTest

@testable import SchriftCore

final class DocumentEndpointsPathTests: XCTestCase {
    func testListPathWithNoFiltersHasNoQueryString() {
        XCTAssertEqual(documentsListPath(), "documents/")
    }

    func testListPathWithIsFavoriteTrue() {
        XCTAssertEqual(documentsListPath(isFavorite: true), "documents/?is_favorite=true")
    }

    func testListPathWithMultipleFilters() {
        let path = documentsListPath(
            isFavorite: false, title: "roadmap", ordering: "-updated_at", page: 2, pageSize: 20)
        XCTAssertTrue(path.hasPrefix("documents/?"))
        XCTAssertTrue(path.contains("is_favorite=false"))
        XCTAssertTrue(path.contains("title=roadmap"))
        XCTAssertTrue(
            path.contains("ordering=-updated_at")
                || path.contains("ordering=-updated_at".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)
        )
        XCTAssertTrue(path.contains("page=2"))
        XCTAssertTrue(path.contains("page_size=20"))
    }

    func testSearchPathSendsPageOnlyPastTheFirst() {
        XCTAssertEqual(documentsSearchPath(query: "Road map"), "documents/search/?q=Road%20map")
        XCTAssertEqual(
            documentsSearchPath(query: "Road map", page: 1), "documents/search/?q=Road%20map",
            "page 1 keeps the path it always had")
        XCTAssertEqual(documentsSearchPath(query: "Road map", page: 2), "documents/search/?q=Road%20map&page=2")
    }
}

final class DocumentEndpointsClientTests: DocumentEndpointsClientTestCase {
    func testListDocumentsRequestsCorrectURLWithQueryString() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Self.paginatedFixture, error: nil)
        }
        let client = makeClient()

        let page = try await client.listDocuments(isFavorite: true, ordering: "-updated_at")

        XCTAssertEqual(page.count, 1)
        XCTAssertEqual(page.results.first?.title, "Q3 Planning")
        let requestedURL = MockURLProtocol.lastRequest?.url?.absoluteString ?? ""
        XCTAssertTrue(requestedURL.hasPrefix("https://docs.example.org/api/v1.0/documents/?"))
        XCTAssertTrue(requestedURL.contains("is_favorite=true"))
    }

    func testSearchDocumentsEncodesQueryInURL() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Self.paginatedFixture, error: nil)
        }
        let client = makeClient()

        _ = try await client.searchDocuments(query: "Q3 Planning")

        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/search/?q=Q3%20Planning")
    }

    func testSearchDocumentsRequestsTheNextPage() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Self.paginatedFixture, error: nil)
        }
        let client = makeClient()

        _ = try await client.searchDocuments(query: "Q3 Planning", page: 3)

        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/search/?q=Q3%20Planning&page=3")
    }

    func testSetFavoriteTrueSendsPostToFavoriteRoute() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 201, headers: [:], body: #"{"detail": "Document marked as favorite"}"#.data(using: .utf8)!,
                error: nil)
        }
        let client = makeClient()
        let id = UUID(uuidString: "8B1B1B1B-1B1B-4B1B-8B1B-1B1B1B1B1B1B")!

        try await client.setFavorite(documentID: id, isFavorite: true)

        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b/favorite/")
    }

    func testSetFavoriteFalseSendsDeleteAndToleratesEmptyBody() async throws {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 204, headers: [:], body: Data(), error: nil) }
        let client = makeClient()
        let id = UUID(uuidString: "8B1B1B1B-1B1B-4B1B-8B1B-1B1B1B1B1B1B")!

        try await client.setFavorite(documentID: id, isFavorite: false)

        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "DELETE")
    }

    /// The single-document body a `GET documents/{id}/` answers with. Unlike the list
    /// endpoints it carries no `content`, so resolving a link is cheap.
    private static let documentFixture = """
        {
            "id": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b",
            "title": "Meeting notes",
            "excerpt": null,
            "abilities": {"update": true},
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
            "user_role": "owner",
            "is_favorite": false
        }
        """.data(using: .utf8)!

    func testDocumentGETsTheTrailingSlashLowercasedUUIDPath() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Self.documentFixture, error: nil)
        }
        let client = makeClient()
        let id = UUID(uuidString: "8B1B1B1B-1B1B-4B1B-8B1B-1B1B1B1B1B1B")!

        let document = try await client.document(documentID: id)

        XCTAssertEqual(document.title, "Meeting notes")
        XCTAssertEqual(document.linkReach, .restricted)
        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b/")
    }

    func testDocumentThrowsForbiddenWhenAccessIsDenied() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }
        let client = makeClient()

        do {
            _ = try await client.document(documentID: UUID())
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .forbidden)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testDocumentThrowsNotFoundForAMissingDocument() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 404, headers: [:], body: Data(), error: nil) }
        let client = makeClient()

        do {
            _ = try await client.document(documentID: UUID())
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .notFound)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    /// Top-level pages for the offline downloader request `ordering=created_at` so edits landing
    /// mid-listing cannot shift rows across page boundaries. Sub-pages keep their server `path`
    /// order and send no `ordering`.
    func testDocumentListPageOrdersTopLevelByCreatedAtAndLeavesChildrenUnordered() async throws {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Self.paginatedFixture, error: nil)
        }
        let client = makeClient()
        let parentID = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEFFFF0000")!

        _ = try await client.documentListPage(under: nil, page: 1)
        _ = try await client.documentListPage(under: nil, page: 2)
        _ = try await client.documentListPage(under: parentID, page: 1)
        _ = try await client.documentListPage(under: parentID, page: 2)

        XCTAssertEqual(
            log.urls,
            [
                "https://docs.example.org/api/v1.0/documents/?ordering=created_at&page_size=200",
                "https://docs.example.org/api/v1.0/documents/?ordering=created_at&page=2&page_size=200",
                "https://docs.example.org/api/v1.0/documents/aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000/children/?page_size=200",
                "https://docs.example.org/api/v1.0/documents/aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000/children/?page=2&page_size=200",
            ])
    }

    /// Omitting `ordering` lets Docs 6.2.0 default to `-subtree_updated_at` and Docs 6.1.1 default
    /// to `-updated_at`, and both response shapes decode cleanly.
    func testListDocumentsWithNoOrderingDecodesDocs62And61Responses() async throws {
        let docs62Body = """
            {
                "count": 1, "next": null, "previous": null,
                "results": [{
                    "id": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b",
                    "title": "Project",
                    "excerpt": null,
                    "abilities": {"update": true, "accesses_manage": true, "accesses_create": false},
                    "computed_link_reach": "restricted", "computed_link_role": null,
                    "created_at": "2026-01-15T10:30:00Z", "creator": null,
                    "depth": 1, "link_role": "reader", "link_reach": "restricted",
                    "numchild": 1, "path": "0001",
                    "updated_at": "2026-01-15T10:30:00Z",
                    "subtree_updated_at": "2026-02-01T12:00:00Z",
                    "user_role": "owner", "is_favorite": false
                }]
            }
            """.data(using: .utf8)!
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let body =
                (request.url?.absoluteString.contains("is_creator_me=false") == true)
                ? Self.paginatedFixture : docs62Body
            return .init(statusCode: 200, headers: [:], body: body, error: nil)
        }
        let client = makeClient()

        let recent = try await client.listDocuments()
        let shared = try await client.listDocuments(isCreatorMe: false)

        XCTAssertEqual(
            log.urls,
            [
                "https://docs.example.org/api/v1.0/documents/",
                "https://docs.example.org/api/v1.0/documents/?is_creator_me=false",
            ])
        let docs62Row = try XCTUnwrap(recent.results.first)
        XCTAssertNotNil(docs62Row.subtreeUpdatedAt)
        XCTAssertFalse(docs62Row.abilities.accessesCreate)
        XCTAssertTrue(docs62Row.abilities.accessesManage)

        let docs61Row = try XCTUnwrap(shared.results.first)
        XCTAssertNil(docs61Row.subtreeUpdatedAt)
        XCTAssertEqual(docs61Row.listUpdatedAt, docs61Row.updatedAt)
    }
}
