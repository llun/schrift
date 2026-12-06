import XCTest

@testable import Schrift
@testable import SchriftCore

/// A 404 is not proof of a deletion. Older docs backends have no `formatted-content/` route
/// at all, and every 404 maps to `.notFound`, so a whole server's documents used to render as
/// "This document is no longer available." with nothing to say otherwise.
@MainActor
final class EditorUnavailableDetailTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "8B1B1B1B-1B1B-4B1B-8B1B-1B1B1B1B1B1B")!
    private var cacheDirectory: URL!
    private var suiteName: String!
    private var userDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorUnavailableDetailTests.\(UUID().uuidString)", isDirectory: true)
        suiteName = "EditorUnavailableDetailTests.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        try? FileManager.default.removeItem(at: cacheDirectory)
        // The save coordinator writes drafts into this suite; without this they persist to
        // disk across runs.
        userDefaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func makeViewModel(diagnostics: APIDiagnosticsLog?) -> EditorViewModel {
        let client = DocsAPIClient(
            baseURL: baseURL,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { [] },
            onRequestFailure: { failure in diagnostics?.record(failure) }
        )
        let draftStore = signedInDraftStore(userDefaults)
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: draftStore,
            replicaStore: ReplicaStore(
                directory: cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: userDefaults)),
            contentCache: contentCache, backgroundTasks: .noop,
            sleep: neverSleep)
        return EditorViewModel(
            client: client, documentID: documentID, title: "Doc", saveCoordinator: coordinator,
            contentCache: contentCache,
            childrenCache: DocumentChildrenCacheStore(userDefaults: userDefaults),
            diagnostics: diagnostics)
    }

    /// Issues the body read the native session issues, then reports its failure the way the
    /// session does — the marker is what keeps an older failure's detail out of this one.
    private func readBodyAndReportUnavailable(
        _ viewModel: EditorViewModel, diagnostics: APIDiagnosticsLog
    ) async {
        let marker = diagnostics.marker()
        _ = try? await viewModel.client.formattedContent(documentID: documentID)
        viewModel.recordNativeUnavailableError(after: marker)
    }

    func testUnavailableDocumentQuotesTheServersOwnResponse() async {
        let diagnostics = APIDiagnosticsLog()
        let viewModel = makeViewModel(diagnostics: diagnostics)
        // Both routes 404 — a genuinely gone document, or a proxy swallowing the path.
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 404, headers: [:], body: Data(#"{"detail":"Not found."}"#.utf8), error: nil)
        }

        await readBodyAndReportUnavailable(viewModel, diagnostics: diagnostics)

        XCTAssertTrue(viewModel.isUnavailable)
        XCTAssertNotNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.errorDetail, "HTTP 404: Not found.")
    }

    /// Offline there is no HTTP response to quote, and the marker must keep an older
    /// failure's detail from being attributed to this one.
    func testTransientFailureOffersNoDetail() async {
        let diagnostics = APIDiagnosticsLog()
        diagnostics.record(RequestFailure(method: "GET", path: "documents/", statusCode: 403, body: Data()))
        let viewModel = makeViewModel(diagnostics: diagnostics)
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        let marker = diagnostics.marker()
        _ = try? await viewModel.client.formattedContent(documentID: documentID)
        viewModel.recordNativeRefreshError(after: marker)

        XCTAssertFalse(viewModel.isUnavailable)
        XCTAssertNil(viewModel.errorDetail)
    }

    /// The detail must quote the document's own response, not the confirmation probe's — the
    /// probe asks about an id the user never opened.
    func testTheDetailQuotesTheDocumentsResponseNotTheProbes() async {
        let diagnostics = APIDiagnosticsLog()
        let viewModel = makeViewModel(diagnostics: diagnostics)
        MockURLProtocol.stubHandler = { request in
            if request.url?.path.contains("00000000") == true {
                return .init(
                    statusCode: 404, headers: ["Content-Type": "application/json"],
                    body: Data(#"{"detail":"probe: wrong reason"}"#.utf8), error: nil)
            }
            return .init(
                statusCode: 404, headers: ["Content-Type": "text/html"],
                body: Data("the document's own reason".utf8), error: nil)
        }

        await readBodyAndReportUnavailable(viewModel, diagnostics: diagnostics)

        XCTAssertEqual(viewModel.errorDetail, "HTTP 404: the document's own reason")
    }

    /// `errorDetail` is only ever rendered beneath `errorKey`'s message, so a detail that
    /// outlives its message is invisible right up until an unrelated later message adopts it —
    /// the user then reads a stale "HTTP 404" under "Couldn't add the subpage."
    func testANewErrorMessageNeverInheritsThePreviousDetail() async {
        let diagnostics = APIDiagnosticsLog()
        let viewModel = makeViewModel(diagnostics: diagnostics)
        // A previous failure with a detail of its own, from a path that leaves the page open
        // (a page the server says is gone refuses `addSubpage` before it can report anything).
        let marker = diagnostics.marker()
        diagnostics.record(
            RequestFailure(
                method: "GET", path: "documents/", statusCode: 404,
                body: Data(#"{"detail":"Not found."}"#.utf8)))
        viewModel.recordNativeRefreshError(after: marker)
        XCTAssertEqual(viewModel.errorDetail, "HTTP 404: Not found.")

        // A different failure, from a code path that carries no detail of its own. It must be
        // a rejection **on the merits** — a 500 now falls back to a local sub-page rather than
        // erroring at all, since a transport-class failure could not have created anything.
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 403, headers: [:], body: Data(), error: nil)
        }
        _ = await viewModel.addSubpage()

        XCTAssertEqual(viewModel.errorKey, .editor_error_add_subpage)
        XCTAssertNil(viewModel.errorDetail, "the previous failure's detail must not be adopted")
    }
}
