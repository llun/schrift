import XCTest

@testable import Schrift
@testable import SchriftCore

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
}
