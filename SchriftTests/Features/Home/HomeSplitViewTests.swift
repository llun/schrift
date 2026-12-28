import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class HomeSplitViewTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "HomeSplitViewTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    /// The detail waits for its shell to appear. If it never stopped waiting, the pane would stay blank.
    func testSplitViewShowsItsOpenPageOnceItAppears() async throws {
        let idiom = UIDevice.current.userInterfaceIdiom
        try XCTSkipUnless(idiom == .pad || idiom == .mac, "an iPhone collapses the split view")
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!,
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let page = try JSONDecoder.docsAPI.decode(
            PaginatedResponse<SchriftCore.Document>.self, from: documentPageFixture([7], hasNext: false)
        ).results[0]
        let host = UIHostingController(
            rootView: HomeSplitView(
                viewModel: HomeViewModel(
                    client: client, cache: DocumentCacheStore(userDefaults: defaults), userDefaults: defaults),
                serverHost: "docs.example.org", serverOrigin: "https://docs.example.org",
                selectedRoute: .constant(DocumentEditorRoute(document: page))
            )
            .environment(LocalizationStore(userDefaults: defaults))
            .environment(AppearanceStore(userDefaults: defaults))
            .environment(ThemeStore(userDefaults: defaults))
            .environment(AttachmentLoader.inert())
            .environment(\.horizontalSizeClass, .regular)
            .defaultAppStorage(defaults))
        let id = page.id.uuidString.lowercased()
        // Only the editor asks for the page itself.
        let asked = expectation(description: "the editor loads its page")
        asked.assertForOverFulfill = false
        MockURLProtocol.stubHandler = { request in
            if request.url!.path.contains(id) { asked.fulfill() }
            return .init(statusCode: 404, headers: [:], body: Data("{}".utf8), error: nil)
        }
        let window = try makeTestWindow()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await fulfillment(of: [asked], timeout: 10)
    }
}
