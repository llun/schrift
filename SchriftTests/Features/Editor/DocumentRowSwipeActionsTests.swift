import XCTest

@testable import Schrift
@testable import SchriftCore

/// The two rules the three swipe surfaces must not drift on. A free function rather than
/// logic inlined in three `ForEach` bodies is exactly so these can be stated once.
final class DocumentRowSwipeActionsTests: XCTestCase {

    /// An administrator's document, unless a test says otherwise: every ability the row consults.
    /// `move` is its own right on the server (owner or administrator), so an editor holds
    /// `update` without it.
    private func abilities(update: Bool = true, move: Bool = true, destroy: Bool = true) -> DocumentAbilities {
        var abilities = DocumentAbilities()
        abilities.update = update
        abilities.move = move
        abilities.destroy = destroy
        return abilities
    }

    private func actions(
        isPendingDelete: Bool = false,
        isLocalDocument: Bool = false,
        isOffline: Bool = false,
        isFavorite: Bool = false,
        offersPin: Bool = true,
        offersDelete: Bool = true,
        abilities: DocumentAbilities? = nil
    ) -> [SwipeRevealAction] {
        documentRowSwipeActions(
            isPendingDelete: isPendingDelete,
            isLocalDocument: isLocalDocument,
            isOffline: isOffline,
            isFavorite: isFavorite,
            offersPin: offersPin,
            offersDelete: offersDelete,
            abilities: abilities ?? self.abilities(),
            keepLabel: "Keep this document",
            pinLabel: "Pin",
            unpinLabel: "Unpin",
            moveLabel: "Move",
            deleteLabel: "Delete",
            onKeep: {}, onTogglePin: {}, onMove: {}, onDelete: {})
    }

    func testAnOrdinaryHomeRowOffersPinThenMoveThenDelete() {
        XCTAssertEqual(actions().map(\.id), ["pin", "move", "delete"])
    }

    /// The server does the move and nothing replays one later, so offline the row does not offer it;
    /// a local document is moved on this device.
    func testMoveIsNotOfferedOfflineExceptForALocalDocument() {
        XCTAssertEqual(actions(isOffline: true).map(\.id), ["pin", "delete"])
        XCTAssertEqual(actions(isLocalDocument: true, isOffline: true).map(\.id), ["move", "delete"])
    }

    /// The caller's own veto, narrower than `abilities`: the Pages drawer draws the open page and
    /// its ancestors as rows, and a delete started from a gesture inside one of them would take
    /// the presenter down mid-interaction. Move stays — it is the same verb the drawer offers
    /// everywhere else.
    func testTheCallersVetoDropsDeleteAndKeepsMove() {
        XCTAssertEqual(actions(offersDelete: false).map(\.id), ["pin", "move"])
        XCTAssertEqual(
            actions(isLocalDocument: true, offersDelete: false).map(\.id), ["move"],
            "and it holds for a locally-created row, whose abilities say yes to nothing")
    }

    /// **A row someone can only read offers neither verb**, so the swipe strip, the context menu
    /// and the VoiceOver actions stop advertising moves and deletions the server would refuse.
    func testAReadOnlyRowOffersNeitherMoveNorDelete() {
        XCTAssertEqual(
            actions(abilities: abilities(update: false, move: false, destroy: false)).map(\.id), ["pin"])
    }

    /// **Move follows `move`, Delete follows `destroy`** — two separate answers on the server,
    /// and neither is `update`: an editor may edit a page it may not move, and moving it is
    /// exactly what the server refuses. Gating Move on `update` offered it to every editor.
    func testMoveFollowsMoveAndDeleteFollowsDestroy() {
        XCTAssertEqual(
            actions(abilities: abilities(update: true, move: true, destroy: false)).map(\.id), ["pin", "move"])
        XCTAssertEqual(
            actions(abilities: abilities(update: true, move: false, destroy: true)).map(\.id), ["pin", "delete"])
        XCTAssertEqual(
            actions(abilities: abilities(update: false, move: true, destroy: false)).map(\.id), ["pin", "move"])
        XCTAssertEqual(
            actions(abilities: abilities(update: true, move: false, destroy: false)).map(\.id), ["pin"])
    }

    /// A row built without a server document has no abilities to consult, and that fails
    /// **closed**: with no answer, the safe reading is that this account may neither move nor
    /// delete it. A local document is the one exception, and it says so through
    /// `isLocalDocument` rather than by guessing here.
    func testUnknownAbilitiesOfferNeitherMoveNorDelete() {
        XCTAssertEqual(
            documentRowSwipeActions(
                isPendingDelete: false, isLocalDocument: false, isOffline: false, isFavorite: false, offersPin: true,
                abilities: nil, keepLabel: "Keep this document", pinLabel: "Pin", unpinLabel: "Unpin",
                moveLabel: "Move", deleteLabel: "Delete",
                onKeep: {}, onTogglePin: {}, onMove: {}, onDelete: {}
            ).map(\.id), ["pin"])
    }

    /// The row's own record claims nothing the server would allow for an id it has never seen —
    /// `move`, `destroy` and `childrenCreate` are all false — yet both verbs work on this
    /// device: the move re-parents the record here, and dropping it is the deletion. This is the
    /// row a sub-page created on this device has, and it lost Delete while the callers passed a
    /// constant `isLocalDocument: false`.
    func testALocalRowKeepsMoveAndDeleteWhateverItsAbilitiesSay() {
        XCTAssertEqual(
            actions(isLocalDocument: true, abilities: abilities(update: true, move: false, destroy: false)).map(\.id),
            ["move", "delete"])
        XCTAssertEqual(
            actions(isLocalDocument: true, abilities: abilities(update: false, move: false, destroy: false)).map(\.id),
            ["move", "delete"])
    }

    /// **The long-press menu lists exactly this array.** `SwipeRevealRow` draws the strip, the
    /// context menu and the VoiceOver actions from one `[SwipeRevealAction]`, and a pinned card
    /// draws its menu from the same builder — so what a Home row offers on long-press is what
    /// this asserts, not a second list that could drift from it.
    func testAHomeRowsMenuOffersTheSameItemsAsItsSwipeStrip() {
        XCTAssertEqual(actions().map(\.id), ["pin", "move", "delete"])
        XCTAssertEqual(actions().map(\.label), ["Pin", "Move", "Delete"])
    }

    func testTheDeleteActionIsDestructive() {
        XCTAssertEqual(actions().last?.role, .destructive)
    }

    func testPinBecomesUnpinForAFavorite() {
        XCTAssertEqual(actions(isFavorite: false).first?.label, "Pin")
        XCTAssertEqual(actions(isFavorite: true).first?.label, "Unpin")
    }

    /// **A row already waiting to be deleted offers only the undo.** Delete would be a no-op
    /// on it, and the row's own tap already means "keep this document" — offering both would
    /// put a destructive action next to its own reversal.
    func testAPendingDeleteRowOffersOnlyKeep() {
        let pending = actions(isPendingDelete: true)
        XCTAssertEqual(pending.map(\.id), ["keep"])
        XCTAssertEqual(pending.first?.label, "Keep this document")
        XCTAssertNotEqual(pending.first?.role, .destructive, "keeping a document destroys nothing")
    }

    func testAPendingDeleteRowOffersOnlyKeepEvenWhereThereWouldBeNoPin() {
        XCTAssertEqual(actions(isPendingDelete: true, offersPin: false).map(\.id), ["keep"])
    }

    /// **A locally-created row offers no Pin.** There is no
    /// `documents/{local-uuid}/favorite/` route, so the request 404s and
    /// `retryableSaveFailure` rightly refuses to retry it — the same gate the Options sheet
    /// applies. Delete stays: dropping the local record *is* the deletion, and it is the only
    /// way to throw such a document away.
    func testALocalRowOffersMoveAndDeleteButNoPin() {
        XCTAssertEqual(actions(isLocalDocument: true).map(\.id), ["move", "delete"])
    }

    /// The Subpages list and the Pages drawer render no pinned state, so offering the action
    /// there would succeed with nothing on the row to show for it.
    func testASurfaceThatDoesNotShowPinnedStateStillOffersMoveAndDelete() {
        XCTAssertEqual(actions(offersPin: false).map(\.id), ["move", "delete"])
    }

    func testEveryActionCarriesANonEmptyLabelForVoiceOver() {
        for configuration in [actions(), actions(isPendingDelete: true), actions(isLocalDocument: true)] {
            for action in configuration {
                XCTAssertFalse(
                    action.label.isEmpty,
                    "\(action.id) has no label — the drawn glyph is accessibilityHidden, so the "
                        + "accessibility action name is the only thing VoiceOver can announce")
            }
        }
    }

    // MARK: - Handler wiring

    /// **The labels and ids above prove nothing about which closure each action runs.** A
    /// mutation swapping the pending-delete action's handler from `onKeep` to `onDelete` left
    /// every other test in this file green — and that inversion is not academic: it would make
    /// "Keep this document", the last chance to recover a queued deletion, open the *delete*
    /// confirmation instead.
    private func firedAction(
        id wanted: String, isPendingDelete: Bool = false, isLocalDocument: Bool = false
    ) -> String? {
        var fired: String?
        let resolved = documentRowSwipeActions(
            isPendingDelete: isPendingDelete,
            isLocalDocument: isLocalDocument,
            isOffline: false,
            isFavorite: false,
            offersPin: true,
            abilities: abilities(),
            keepLabel: "Keep this document",
            pinLabel: "Pin",
            unpinLabel: "Unpin",
            moveLabel: "Move",
            deleteLabel: "Delete",
            onKeep: { fired = "keep" },
            onTogglePin: { fired = "pin" },
            onMove: { fired = "move" },
            onDelete: { fired = "delete" })
        resolved.first { $0.id == wanted }?.handler()
        return fired
    }

    func testTheKeepActionRunsTheUndoHandlerAndNotTheDelete() {
        XCTAssertEqual(firedAction(id: "keep", isPendingDelete: true), "keep")
    }

    func testThePinActionRunsTheToggleHandler() {
        XCTAssertEqual(firedAction(id: "pin"), "pin")
    }

    func testTheMoveActionRunsTheMoveHandler() {
        XCTAssertEqual(firedAction(id: "move"), "move")
    }

    /// A locally-created document is movable — unlike Pin, its move is a re-parenting of the
    /// pending record on this device rather than a request the server would 404.
    func testALocalRowsMoveRunsTheMoveHandler() {
        XCTAssertEqual(firedAction(id: "move", isLocalDocument: true), "move")
    }

    func testTheDeleteActionRunsTheDeleteHandler() {
        XCTAssertEqual(firedAction(id: "delete"), "delete")
    }

    func testALocalRowsDeleteStillRunsTheDeleteHandler() {
        XCTAssertEqual(firedAction(id: "delete", isLocalDocument: true), "delete")
    }
}
