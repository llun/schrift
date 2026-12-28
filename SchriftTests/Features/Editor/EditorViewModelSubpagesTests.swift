import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class EditorViewModelSubpagesTests: EditorViewModelTestCase {
    func testDownloadedSubpagesShowWhenNoListOfThemWasFetched() async {
        let (viewModel, _, _, contentCache) = makeEnvironment()
        contentCache.saveOfflineLibrary(offlineLibrary(root: viewModel.documentID, child: pagedID(2)))

        viewModel.seedNativeMetadataIfNeeded()

        XCTAssertEqual(viewModel.subpages?.map(\.id), [pagedID(2)])
    }

    func testHandleDidDeletePurgesCacheAndDrafts() async {
        let (viewModel, _, draftStore, contentCache) = makeEnvironment()
        contentCache.save(cachedEntry())
        draftStore.save(PendingDraft(documentID: documentID, title: "D", markdown: "# D", updatedAt: Date()))

        viewModel.handleDidDelete()

        XCTAssertNil(contentCache.content(for: documentID))
        XCTAssertNil(draftStore.draft(for: documentID))
    }

    /// A **queued** deletion is still cancellable, so the teardown purges nothing: the draft
    /// and the cached body are exactly what the undo restores.
    /// `DocumentSaveCoordinator.completePendingDelete` removes them when the DELETE really
    /// lands, in an order a crash cannot tear.
    func testHandleDidQueueDeleteEndsTheSessionWithoutPurging() async {
        let (viewModel, _, draftStore, contentCache) = makeEnvironment()
        contentCache.save(cachedEntry())
        draftStore.save(PendingDraft(documentID: documentID, title: "D", markdown: "# D", updatedAt: Date()))

        viewModel.handleDidQueueDelete()

        XCTAssertNotNil(contentCache.content(for: documentID), "kept for the undo")
        XCTAssertNotNil(draftStore.draft(for: documentID), "and so is the body")
        XCTAssertTrue(viewModel.isDocumentDiscarded, "but nothing here may write again")
    }

    /// The revive is the one completion that runs with an editor open — deferring it would
    /// leave the draft stranded and failing under the dead id — so this screen can be left
    /// live on an id the server no longer has. A keystroke there would write a fresh draft
    /// under that dead id and PATCH into a 404. Ending the session stops new edits being
    /// written somewhere that can never sync.
    func testALandedDeletionOfThisDocumentEndsTheSession() async {
        let env = makeEnvironment()

        env.coordinator.announceDocumentDeletedForTesting(documentID)

        XCTAssertTrue(env.viewModel.isDocumentDiscarded, "nothing here may write again")
        XCTAssertNil(env.contentCache.content(for: documentID), "and its local copies are gone")
    }

    /// The editor stays open beside Settings on the Mac, so nothing else would read the list again.
    func testARestoredSubpageComesBackToTheOpenPage() async {
        let env = makeEnvironment()
        let child = "77777777-7777-4777-8777-777777777777"
        let body = Data(
            """
            {"count": 1, "next": null, "previous": null, "results": [{
                "id": "\(child)", "title": "Back", "abilities": {}, "link_reach": "restricted",
                "link_role": "reader", "created_at": "2026-01-15T10:30:00Z", "depth": 2, "numchild": 0,
                "path": "00010001", "updated_at": "2026-01-15T10:30:00Z", "user_role": "owner"}]}
            """.utf8)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        env.coordinator.documentWasRestored(UUID(uuidString: child)!)
        await waitUntil { env.viewModel.subpages?.isEmpty == false }

        XCTAssertEqual(env.viewModel.subpages?.map(\.id), [UUID(uuidString: child)!])
    }
}
