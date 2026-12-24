import XCTest

@testable import Schrift

/// The one list both the Options sheet and the Mac "…" menu render, so the two routes to the
/// same verbs cannot drift on which rows appear or which are disabled.
final class OptionsActionsTests: XCTestCase {

    /// An administrator's document, unless a test says otherwise: every ability the sheet
    /// consults. `move` is its own right on the server, so an editor holds `update` without it.
    private func abilities(update: Bool = true, move: Bool = true, destroy: Bool = true) -> DocumentAbilities {
        var abilities = DocumentAbilities()
        abilities.update = update
        abilities.move = move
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
            isLocalDocument: false, isOffline: false, canOpenOutline: true, canShare: true, abilities: abilities())
        XCTAssertEqual(
            actions.map(\.kind), [.outline, .pin, .copyLink, .share, .versionHistory, .move, .delete])
        XCTAssertTrue(actions.allSatisfy(\.isEnabled))
    }

    /// Share is hidden offline; Version history and Move stay, disabled, so the explanation has a home.
    func testOfflineDropsShareAndDisablesVersionHistoryAndMove() {
        let actions = optionsActions(
            isLocalDocument: false, isOffline: true, canOpenOutline: true, canShare: true, abilities: abilities())
        XCTAssertEqual(actions.map(\.kind), [.outline, .pin, .copyLink, .versionHistory, .move, .delete])
        XCTAssertEqual(actions.filter { !$0.isEnabled }.map(\.kind), [.versionHistory, .move])
    }

    /// A locally-created document has no server copy, so only the actions that work on this
    /// device remain.
    func testALocalDocumentOffersOnlyOutlineMoveAndDelete() {
        XCTAssertEqual(kinds(isLocalDocument: true), [.outline, .move, .delete])
    }

    func testALocalDocumentOffersMoveAndDeleteEvenOffline() {
        let actions = optionsActions(
            isLocalDocument: true, isOffline: true, canOpenOutline: true, canShare: true, abilities: abilities())
        XCTAssertEqual(actions.map(\.kind), [.outline, .move, .delete])
        XCTAssertTrue(actions.allSatisfy(\.isEnabled))
    }

    func testNoOutlineLeavesTheRestInOrder() {
        XCTAssertEqual(
            kinds(canOpenOutline: false), [.pin, .copyLink, .share, .versionHistory, .move, .delete])
    }

    /// **Someone who can only read is not offered Move or Delete.** The sheet used to show both
    /// to every account, and each one only failed after the request.
    func testAReadOnlyDocumentOffersNeitherMoveNorDelete() {
        XCTAssertEqual(
            kinds(abilities: abilities(update: false, move: false, destroy: false)),
            [.outline, .pin, .copyLink, .share, .versionHistory])
    }

    /// Move follows the server's own `move` and Delete its `destroy`, which are granted
    /// independently of each other and of `update`: an editor holds `update` alone, so the sheet
    /// offered Move to someone the server would refuse.
    func testMoveFollowsMoveAndDeleteFollowsDestroy() {
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: true, destroy: false)),
            [.outline, .pin, .copyLink, .share, .versionHistory, .move])
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: false, destroy: true)),
            [.outline, .pin, .copyLink, .share, .versionHistory, .delete])
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: false, destroy: false)),
            [.outline, .pin, .copyLink, .share, .versionHistory])
    }

    /// A screen opened without a row (a link with no list entry) has no abilities to consult, and
    /// that fails **closed**: the same rule Add a subpage and the Share sheet follow, so one
    /// missing row cannot mean three different things.
    func testAMissingRowOffersNeitherMoveNorDelete() {
        XCTAssertEqual(
            optionsActions(
                isLocalDocument: false, isOffline: false, canOpenOutline: true, canShare: true,
                abilities: nil
            ).map(\.kind), [.outline, .pin, .copyLink, .share, .versionHistory])
    }

    /// A locally-created document claims only what the server would allow for an id it has never
    /// seen, so its dictionary says no to both — while both work on this device.
    func testALocalDocumentKeepsMoveAndDeleteWhateverItsAbilitiesSay() {
        XCTAssertEqual(
            kinds(isLocalDocument: true, abilities: abilities(update: true, move: false, destroy: false)),
            [.outline, .move, .delete])
    }

    /// A local document opened with **no** row behind it (its screen has no list entry to ask) is
    /// still its own exception: `isLocalDocument` is the answer, not the dictionary.
    func testALocalDocumentWithoutARowStillOffersMoveAndDelete() {
        XCTAssertEqual(
            optionsActions(
                isLocalDocument: true, isOffline: false, canOpenOutline: true, canShare: true,
                abilities: nil
            ).map(\.kind), [.outline, .move, .delete])
    }

    func testNoShareDropsTheShareRow() {
        XCTAssertEqual(
            kinds(canShare: false), [.outline, .pin, .copyLink, .versionHistory, .move, .delete])
    }
}
