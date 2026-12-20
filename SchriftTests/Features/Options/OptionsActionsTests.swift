import XCTest

@testable import Schrift

/// The one list both the Options sheet and the Mac "…" menu render, so the two routes to the
/// same verbs cannot drift on which rows appear or which are disabled.
final class OptionsActionsTests: XCTestCase {

    /// An editor's document, unless a test says otherwise: every ability the sheet consults.
    private func abilities(update: Bool = true, destroy: Bool = true) -> DocumentAbilities {
        var abilities = DocumentAbilities()
        abilities.update = update
        abilities.destroy = destroy
        return abilities
    }

    private func kinds(
        isLocalDocument: Bool = false, isOffline: Bool = false, canOpenOutline: Bool = true,
        canShare: Bool = true, abilities: DocumentAbilities? = nil
    ) -> [OptionsAction.Kind] {
        optionsActions(
            isLocalDocument: isLocalDocument, isOffline: isOffline, canOpenOutline: canOpenOutline,
            canShare: canShare, abilities: abilities ?? self.abilities()
        ).map(\.kind)
    }

    func testAServerDocumentOnlineOffersEveryActionInDisplayOrder() {
        let actions = optionsActions(
            isLocalDocument: false, isOffline: false, canOpenOutline: true, canShare: true, abilities: nil)
        XCTAssertEqual(
            actions.map(\.kind), [.outline, .pin, .copyLink, .share, .versionHistory, .move, .delete])
        XCTAssertTrue(actions.allSatisfy(\.isEnabled))
    }

    /// Share is hidden offline; Version history stays, disabled, so the explanation has a home.
    func testOfflineDropsShareAndDisablesVersionHistory() {
        let actions = optionsActions(
            isLocalDocument: false, isOffline: true, canOpenOutline: true, canShare: true, abilities: nil)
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

    /// **Someone who can only read is not offered Move or Delete.** The sheet used to show both
    /// to every account, and each one only failed after the request.
    func testAReadOnlyDocumentOffersNeitherMoveNorDelete() {
        XCTAssertEqual(
            kinds(abilities: abilities(update: false, destroy: false)),
            [.outline, .pin, .copyLink, .share, .versionHistory])
    }

    /// The two are gated independently, because the server grants them independently: an editor
    /// may move a page it may not delete.
    func testMoveAndDeleteAreGatedSeparately() {
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, destroy: false)),
            [.outline, .pin, .copyLink, .share, .versionHistory, .move])
        XCTAssertEqual(
            kinds(abilities: abilities(update: false, destroy: true)),
            [.outline, .pin, .copyLink, .share, .versionHistory, .delete])
    }

    /// A screen opened without a row (a link with no list entry) has no abilities to consult.
    /// The verbs stay, and the server answers for itself — hiding them would remove the only way
    /// to move or delete that page.
    func testUnknownAbilitiesLeaveMoveAndDeleteInPlace() {
        XCTAssertEqual(
            optionsActions(
                isLocalDocument: false, isOffline: false, canOpenOutline: true, canShare: true,
                abilities: nil
            ).map(\.kind), [.outline, .pin, .copyLink, .share, .versionHistory, .move, .delete])
    }

    /// A locally-created document claims only what the server would allow for an id it has never
    /// seen, so its dictionary says no to both — while both work on this device.
    func testALocalDocumentKeepsMoveAndDeleteWhateverItsAbilitiesSay() {
        XCTAssertEqual(
            kinds(isLocalDocument: true, abilities: abilities(update: false, destroy: false)),
            [.outline, .move, .delete])
    }

    func testNoShareDropsTheShareRow() {
        XCTAssertEqual(
            kinds(canShare: false), [.outline, .pin, .copyLink, .versionHistory, .move, .delete])
    }
}
