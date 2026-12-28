import XCTest

@testable import Schrift

/// The one list both the Options sheet and the Mac "…" menu render, so the two routes to the
/// same verbs cannot drift on which rows appear or which are disabled.
final class OptionsActionsTests: XCTestCase {

    /// An administrator's document, unless a test says otherwise: every ability the sheet
    /// consults. `move` is its own right on the server, so an editor holds `update` without it.
    private func abilities(
        update: Bool = true, move: Bool = true, duplicate: Bool = true, destroy: Bool = true
    ) -> DocumentAbilities {
        var abilities = DocumentAbilities()
        abilities.update = update
        abilities.move = move
        abilities.duplicate = duplicate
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
            actions.map(\.kind),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory, .move, .duplicate, .delete])
        XCTAssertTrue(actions.allSatisfy(\.isEnabled))
    }

    /// Share is hidden offline; Version history, Move and Duplicate stay, disabled, so the
    /// explanation has a home.
    func testOfflineDropsShareAndDisablesVersionHistoryMoveAndDuplicate() {
        let actions = optionsActions(
            isLocalDocument: false, isOffline: true, canOpenOutline: true, canShare: true, abilities: abilities())
        XCTAssertEqual(
            actions.map(\.kind),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .versionHistory, .move, .duplicate, .delete])
        XCTAssertEqual(actions.filter { !$0.isEnabled }.map(\.kind), [.versionHistory, .move, .duplicate])
    }

    /// A locally-created document has no server copy, so only the actions that work on this
    /// device remain.
    func testALocalDocumentOffersOnlyOutlineMoveAndDelete() {
        XCTAssertEqual(kinds(isLocalDocument: true), [.outline, .findInPage, .move, .delete])
    }

    func testALocalDocumentOffersMoveAndDeleteEvenOffline() {
        let actions = optionsActions(
            isLocalDocument: true, isOffline: true, canOpenOutline: true, canShare: true, abilities: abilities())
        XCTAssertEqual(actions.map(\.kind), [.outline, .findInPage, .move, .delete])
        XCTAssertTrue(actions.allSatisfy(\.isEnabled))
    }

    func testHideCompletedFollowsTheOutlineOnlyWhereItIsOffered() {
        let offered = optionsActions(
            isLocalDocument: true, isOffline: true, canOpenOutline: true, canShare: true, abilities: abilities(),
            offersHideCompleted: true)
        XCTAssertEqual(offered.map(\.kind), [.outline, .findInPage, .hideCompleted, .move, .delete])
        XCTAssertFalse(kinds().contains(.hideCompleted))
    }

    func testVersionHistoryIsHiddenOnlyWhereTheServerRefusesIt() {
        XCTAssertTrue(kinds(abilities: DocumentAbilities()).contains(.versionHistory))
        var visitor = DocumentAbilities()
        visitor.versionsList = false
        XCTAssertFalse(kinds(abilities: visitor).contains(.versionHistory))
    }

    func testNoOutlineLeavesTheRestInOrder() {
        XCTAssertEqual(
            kinds(canOpenOutline: false),
            [.pin, .copyLink, .shareLink, .share, .versionHistory, .move, .duplicate, .delete])
    }

    /// **Someone who can only read is not offered Move or Delete.** The sheet used to show both
    /// to every account, and each one only failed after the request.
    func testAReadOnlyDocumentOffersNeitherMoveDuplicateNorDelete() {
        XCTAssertEqual(
            kinds(abilities: abilities(update: false, move: false, duplicate: false, destroy: false)),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory])
    }

    /// Move follows the server's own `move` and Delete its `destroy`, which are granted
    /// independently of each other and of `update`: an editor holds `update` alone, so the sheet
    /// offered Move to someone the server would refuse.
    func testMoveFollowsMoveAndDeleteFollowsDestroy() {
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: true, duplicate: false, destroy: false)),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory, .move])
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: false, duplicate: false, destroy: true)),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory, .delete])
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: false, duplicate: false, destroy: false)),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory])
    }

    /// Duplicate is its own right, and it sits just above Delete — the row an accidental tap must
    /// not land next to.
    func testDuplicateFollowsDuplicateAndSitsAboveDelete() {
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: false, duplicate: true, destroy: false)),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory, .duplicate])
        XCTAssertEqual(
            kinds(abilities: abilities(update: true, move: true, duplicate: false, destroy: true)),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory, .move, .delete])
    }

    /// A screen opened without a row (a link with no list entry) has no abilities to consult, and
    /// that fails **closed**: the same rule Add a subpage and the Share sheet follow, so one
    /// missing row cannot mean three different things.
    func testAMissingRowOffersNeitherMoveDuplicateNorDelete() {
        XCTAssertEqual(
            optionsActions(
                isLocalDocument: false, isOffline: false, canOpenOutline: true, canShare: true,
                abilities: nil
            ).map(\.kind), [.outline, .findInPage, .pin, .copyLink, .shareLink, .share, .versionHistory])
    }

    /// A locally-created document claims only what the server would allow for an id it has never
    /// seen, so its dictionary says no to both — while both work on this device.
    func testALocalDocumentKeepsMoveAndDeleteWhateverItsAbilitiesSay() {
        XCTAssertEqual(
            kinds(isLocalDocument: true, abilities: abilities(update: true, move: false, destroy: false)),
            [.outline, .findInPage, .move, .delete])
    }

    /// A local document opened with **no** row behind it (its screen has no list entry to ask) is
    /// still its own exception: `isLocalDocument` is the answer, not the dictionary.
    func testALocalDocumentWithoutARowStillOffersMoveAndDelete() {
        XCTAssertEqual(
            optionsActions(
                isLocalDocument: true, isOffline: false, canOpenOutline: true, canShare: true,
                abilities: nil
            ).map(\.kind), [.outline, .findInPage, .move, .delete])
    }

    func testNoShareDropsTheShareRow() {
        XCTAssertEqual(
            kinds(canShare: false),
            [.outline, .findInPage, .pin, .copyLink, .shareLink, .versionHistory, .move, .duplicate, .delete])
    }
}
