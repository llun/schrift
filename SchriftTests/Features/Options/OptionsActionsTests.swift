import XCTest

@testable import Schrift

/// The one list both the Options sheet and the Mac "…" menu render, so the two routes to the
/// same verbs cannot drift on which rows appear or which are disabled.
final class OptionsActionsTests: XCTestCase {

    private func kinds(
        isLocalDocument: Bool = false, isOffline: Bool = false, canOpenOutline: Bool = true,
        canShare: Bool = true
    ) -> [OptionsAction.Kind] {
        optionsActions(
            isLocalDocument: isLocalDocument, isOffline: isOffline, canOpenOutline: canOpenOutline,
            canShare: canShare
        ).map(\.kind)
    }

    func testAServerDocumentOnlineOffersEveryActionInDisplayOrder() {
        let actions = optionsActions(
            isLocalDocument: false, isOffline: false, canOpenOutline: true, canShare: true)
        XCTAssertEqual(
            actions.map(\.kind), [.outline, .pin, .copyLink, .share, .versionHistory, .move, .delete])
        XCTAssertTrue(actions.allSatisfy(\.isEnabled))
    }

    /// Share is hidden offline; Version history stays, disabled, so the explanation has a home.
    func testOfflineDropsShareAndDisablesVersionHistory() {
        let actions = optionsActions(
            isLocalDocument: false, isOffline: true, canOpenOutline: true, canShare: true)
        XCTAssertEqual(actions.map(\.kind), [.outline, .pin, .copyLink, .versionHistory, .move, .delete])
        XCTAssertEqual(actions.first { $0.kind == .versionHistory }?.isEnabled, false)
    }

    /// A locally-created document has no server copy, so only the actions that work on this
    /// device remain.
    func testALocalDocumentOffersOnlyOutlineMoveAndDelete() {
        XCTAssertEqual(kinds(isLocalDocument: true), [.outline, .move, .delete])
    }

    func testALocalDocumentOffersMoveAndDeleteEvenOffline() {
        XCTAssertEqual(kinds(isLocalDocument: true, isOffline: true), [.outline, .move, .delete])
    }

    func testNoOutlineLeavesTheRestInOrder() {
        XCTAssertEqual(
            kinds(canOpenOutline: false), [.pin, .copyLink, .share, .versionHistory, .move, .delete])
    }

    func testNoShareDropsTheShareRow() {
        XCTAssertEqual(
            kinds(canShare: false), [.outline, .pin, .copyLink, .versionHistory, .move, .delete])
    }
}
