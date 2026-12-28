import XCTest

@testable import Schrift
@testable import SchriftCore

/// Copy link and Duplicate in a document row's long-press menu.
@MainActor
final class DocumentRowPageActionsTests: XCTestCase {
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    override func tearDown() async throws {
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    private func document(duplicate: Bool = true) -> Document {
        var abilities = DocumentAbilities()
        abilities.duplicate = duplicate
        abilities.move = true
        abilities.destroy = true
        return Document(
            id: documentID, title: "Plan", excerpt: nil, abilities: abilities,
            linkReach: .restricted, linkRole: .reader, isFavorite: false, depth: 1, numchild: 0, path: "0001",
            createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)
    }

    private func pageActions(
        duplicate: Bool = true, isLocalDocument: Bool = false, isOffline: Bool = false
    ) -> [SwipeRevealAction] {
        documentRowPageActions(
            for: document(duplicate: duplicate), isLocalDocument: isLocalDocument, isOffline: isOffline,
            copyLinkLabel: "Copy link", duplicateLabel: "Duplicate", onCopyLink: {}, onDuplicate: {})
    }

    private func menu(_ actions: DocumentRowPageActions, hasServerSubpages: Bool = false) -> [SwipeRevealAction] {
        actions.menu(
            for: document(),
            client: DocsAPIClient(
                baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
                cookieProvider: { [] }),
            serverOrigin: "https://docs.example.org", saveCoordinator: nil, signedInUser: SignedInUserStore(),
            availability: OnlineAvailability(), hasServerSubpages: hasServerSubpages, loc: LocalizationStore())
    }

    func testTheMenuReadsPinCopyLinkDuplicateMoveDeleteAndTheStripKeepsItsThree() {
        let actions = documentRowSwipeActions(
            isPendingDelete: false, isLocalDocument: false, isOffline: false, isFavorite: false, offersPin: true,
            abilities: document().abilities, pageActions: pageActions(), keepLabel: "Keep", pinLabel: "Pin",
            unpinLabel: "Unpin", moveLabel: "Move", deleteLabel: "Delete",
            onKeep: {}, onTogglePin: {}, onMove: {}, onDelete: {})
        XCTAssertEqual(actions.map(\.id), ["pin", "copyLink", "duplicate", "move", "delete"])
        XCTAssertEqual(actions.filter { !$0.isMenuOnly }.map(\.id), ["pin", "move", "delete"])
    }

    func testOnlyWhatTheServerCanDoIsOffered() {
        XCTAssertEqual(pageActions(duplicate: false).map(\.id), ["copyLink"])
        XCTAssertEqual(pageActions(isOffline: true).map(\.id), ["copyLink"])
        XCTAssertTrue(pageActions(isLocalDocument: true).isEmpty, "the server has no copy to link to")
    }

    func testDuplicateHandsOverTheServersCopy() async {
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 201, headers: [:],
                body: Data(
                    """
                    {"id": "22222222-2222-4222-8222-222222222222", "title": "Plan (copy)", "abilities": {},
                     "link_reach": "restricted", "link_role": "reader", "created_at": "2026-01-15T10:30:00Z",
                     "depth": 1, "numchild": 0, "path": "0002", "updated_at": "2026-01-15T10:30:00Z",
                     "user_role": "owner"}
                    """.utf8), error: nil)
        }
        let actions = DocumentRowPageActions()
        menu(actions).last?.handler()
        await waitUntil { actions.copy != nil }
        XCTAssertEqual(actions.copy?.title, "Plan (copy)")
        XCTAssertFalse(actions.isDuplicating)
    }

    func testAFailedDuplicateSaysSoAndHandsOverNothing() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let actions = DocumentRowPageActions()
        menu(actions).last?.handler()
        let failure = LocalizationStore()[.options_error_duplicate]
        await waitUntil { actions.toastMessage?.text == failure }
        XCTAssertNil(actions.copy)
    }

    func testAPageWithSubpagesAsksBeforeAnythingIsSent() {
        let actions = DocumentRowPageActions()
        menu(actions, hasServerSubpages: true).last?.handler()
        XCTAssertNotNil(actions.awaitingAnswer)
        XCTAssertNil(MockURLProtocol.lastRequest)
    }
}
