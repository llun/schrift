import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class SidebarArrowKeysTests: XCTestCase {
    private let docs = (0..<3).map { _ in
        Document(
            id: UUID(), title: nil, excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, computedLinkReach: nil, computedLinkRole: nil, isFavorite: false,
            depth: 1, numchild: 0, path: "0000", createdAt: Date(), updatedAt: Date(),
            userRole: .owner, creator: nil)
    }

    func testArrowsMoveToTheNeighbouringRow() {
        XCTAssertEqual(adjacentDocument(in: docs, from: docs[1].id, step: 1)?.id, docs[2].id)
        XCTAssertEqual(adjacentDocument(in: docs, from: docs[1].id, step: -1)?.id, docs[0].id)
    }

    func testArrowsStopAtEitherEnd() {
        XCTAssertNil(adjacentDocument(in: docs, from: docs[2].id, step: 1))
        XCTAssertNil(adjacentDocument(in: docs, from: docs[0].id, step: -1))
    }

    /// Nothing open, or the open document is not in the list (a subpage, or filtered by search).
    func testWithNoRowSelectedDownStartsAtTheTopAndUpAtTheBottom() {
        XCTAssertEqual(adjacentDocument(in: docs, from: nil, step: 1)?.id, docs[0].id)
        XCTAssertEqual(adjacentDocument(in: docs, from: UUID(), step: -1)?.id, docs[2].id)
        XCTAssertNil(adjacentDocument(in: [], from: nil, step: 1))
    }

    func testRowsPendingDeletionArePassedOver() {
        let pending: Set<UUID> = [docs[1].id]
        XCTAssertEqual(
            adjacentDocument(in: docs, from: docs[0].id, step: 1) { pending.contains($0.id) }?.id, docs[2].id)
        XCTAssertEqual(
            adjacentDocument(in: docs, from: docs[2].id, step: -1) { pending.contains($0.id) }?.id, docs[0].id)
    }

    // MARK: - Expanded subpages

    private let suiteName = "SidebarArrowKeysTests.\(UUID().uuidString)"

    override func tearDown() async throws {
        MockURLProtocol.reset()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func child(_ id: UUID) -> Document {
        Document(
            id: id, title: "Subpage", excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, computedLinkReach: nil, computedLinkRole: nil, isFavorite: false,
            depth: 2, numchild: 0, path: "0001.0001", createdAt: Date(), updatedAt: Date(),
            userRole: .owner, creator: nil)
    }

    /// ↓ from a row whose subpages are drawn under it reaches the first of them, not the row below:
    /// the subpages are on screen, so they are in the order the arrows walk.
    func testAnExpandedRowsSubpagesAreInTheNavigableOrder() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        // Work Offline, so the level is served from the cache and no request is made.
        defaults.set(true, forKey: "schrift.workOffline")
        let cache = DocumentChildrenCacheStore(userDefaults: defaults)
        let tree = PagesTreeViewModel(rootID: UUID(), client: client, cache: cache, userDefaults: defaults)
        let subpageID = UUID()
        cache.save([child(subpageID)], for: docs[0].id)
        await tree.toggle(docs[0])

        let rows = navigableListRows(docs, tree: tree)

        XCTAssertEqual(rows.map(\.id), [docs[0].id, subpageID, docs[1].id, docs[2].id])
        XCTAssertEqual(adjacentDocument(in: rows, from: docs[0].id, step: 1)?.id, subpageID)
        XCTAssertEqual(adjacentDocument(in: rows, from: subpageID, step: 1)?.id, docs[1].id)
    }

    /// Collapsed, the list is the plain one: a subpage that is not drawn is not navigable.
    func testACollapsedRowKeepsTheListFlat() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        // Work Offline, so the level is served from the cache and no request is made.
        defaults.set(true, forKey: "schrift.workOffline")
        let cache = DocumentChildrenCacheStore(userDefaults: defaults)
        let tree = PagesTreeViewModel(rootID: UUID(), client: client, cache: cache, userDefaults: defaults)
        cache.save([child(UUID())], for: docs[0].id)

        XCTAssertEqual(navigableListRows(docs, tree: tree).map(\.id), docs.map(\.id))
        XCTAssertEqual(navigableListRows(docs, tree: nil).map(\.id), docs.map(\.id))
    }
}
