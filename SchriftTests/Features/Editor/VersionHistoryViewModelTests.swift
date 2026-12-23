import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class VersionHistoryViewModelTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeViewModel() -> VersionHistoryViewModel {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        return VersionHistoryViewModel(client: client, documentID: documentID)
    }

    /// Two versions an hour apart read alike as "2 mo. ago"; the time is what tells them apart.
    func testARowNamesTheDayAndTimeOfItsVersion() throws {
        func title(_ iso: String) throws -> String {
            versionRowTitle(
                DocumentVersion(id: iso, lastModified: try Date(iso, strategy: .iso8601), isCurrent: false),
                locale: Locale(identifier: "en_US"))
        }
        let earlier = try title("2026-07-11T14:32:00Z")
        XCTAssertTrue(earlier.contains("2026"))
        XCTAssertTrue(earlier.contains(":32"))
        XCTAssertNotEqual(earlier, try title("2026-07-11T15:32:00Z"))
    }

    func testLoadSuccessPopulatesVersionsAndClearsError() async {
        let responseBody = #"""
            {"versions":[{"version_id":"v1","last_modified":"2026-07-11T15:04:00Z","is_current":true},{"version_id":"v2","last_modified":"2026-07-11T14:32:00Z"}]}
            """#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: responseBody, error: nil) }
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertEqual(viewModel.versions.count, 2)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testLoadFailureSetsErrorKeyAndLeavesVersionsEmpty() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertTrue(viewModel.versions.isEmpty)
        XCTAssertEqual(viewModel.errorKey, .versions_error)
        XCTAssertFalse(viewModel.isLoading)
    }

    /// Docs 6 removed the versions route (Django's HTML 404): that is not a failure to show
    /// in red, it is "history lives on the web", where the sheet's restore row already leads.
    func testAMissingVersionsRouteSaysHistoryIsOnTheWebInsteadOfAnError() async {
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 404, headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data("<html><body>Not Found</body></html>".utf8), error: nil)
        }
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertTrue(viewModel.isHistoryOnWebOnly)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.versions.isEmpty)
        XCTAssertFalse(viewModel.isLoading)
    }

    /// A JSON 404 is about the document, not the route, so it stays an ordinary error.
    func testADocumentNotFoundIsStillAnError() async {
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 404, headers: ["Content-Type": "application/json"],
                body: Data(#"{"detail":"Not found."}"#.utf8), error: nil)
        }
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertFalse(viewModel.isHistoryOnWebOnly)
        XCTAssertEqual(viewModel.errorKey, .versions_error)
    }
}
