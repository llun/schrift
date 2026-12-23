import XCTest

@testable import Schrift
@testable import SchriftCore

/// What the Mac menu bar offers: the File menu's document actions follow the Mac "…" menu's own
/// rows, and a command whose screen is absent, that the document does not offer, or that a sheet
/// covers is disabled rather than run against something the user cannot see.
final class MacMenuCommandsTests: XCTestCase {

    private func actions(
        isLocalDocument: Bool = false, isOffline: Bool = false,
        abilities: DocumentAbilities = .administrator
    ) -> MacDocumentMenuActions {
        MacDocumentMenuActions(
            rows: optionsActions(
                isLocalDocument: isLocalDocument, isOffline: isOffline, canOpenOutline: false,
                canShare: true, abilities: abilities),
            pinTitle: .options_pin, run: { _ in })
    }

    private let documentKinds: [OptionsAction.Kind] = [.share, .pin, .move, .delete]

    func testAnOrdinaryDocumentOffersEveryFileMenuItem() {
        for kind in documentKinds {
            XCTAssertTrue(macOffersDocumentAction(kind, of: actions()), "\(kind)")
        }
    }

    /// A document created on this device has no server copy to share, and Share is hidden offline.
    func testShareIsOfferedOnlyForAServerDocumentOnline() {
        XCTAssertFalse(macOffersDocumentAction(.share, of: actions(isLocalDocument: true)))
        XCTAssertFalse(macOffersDocumentAction(.share, of: actions(isOffline: true)))
    }

    /// Move and Delete stay for a local document: re-parenting and throwing it away are the only
    /// ways to handle one.
    func testALocalDocumentKeepsMoveAndDelete() {
        XCTAssertTrue(macOffersDocumentAction(.move, of: actions(isLocalDocument: true, isOffline: true)))
        XCTAssertTrue(macOffersDocumentAction(.delete, of: actions(isLocalDocument: true, isOffline: true)))
    }

    /// The server's own answers decide, as in the "…" menu: a reader gets neither from the menu bar.
    func testAReaderIsNotOfferedMoveOrDelete() {
        let reader = actions(abilities: DocumentAbilities())
        XCTAssertFalse(macOffersDocumentAction(.move, of: reader))
        XCTAssertFalse(macOffersDocumentAction(.delete, of: reader))
        XCTAssertTrue(macOffersDocumentAction(.pin, of: reader))
    }

    func testNoOpenDocumentOffersNothing() {
        for kind in documentKinds {
            XCTAssertFalse(macOffersDocumentAction(kind, of: nil), "\(kind)")
        }
    }

    /// Version history is the one row that stays listed while it cannot run, so the row's own
    /// enabled flag has to reach the File menu too.
    func testADisabledRowIsNotOffered() {
        let rows = [OptionsAction(kind: .versionHistory, isEnabled: false)]
        let disabled = MacDocumentMenuActions(rows: rows, pinTitle: .options_pin, run: { _ in })
        XCTAssertFalse(macOffersDocumentAction(.versionHistory, of: disabled))
        XCTAssertTrue(macOffersDocumentAction(.versionHistory, of: actions()))
    }

    func testACommandRunsOnlyWhileItsScreenPublishesItAndNoSheetCoversTheWindow() {
        XCTAssertTrue(macMenuCommandEnabled(published: true, sheetCoversWindow: false))
        XCTAssertFalse(macMenuCommandEnabled(published: true, sheetCoversWindow: true))
        XCTAssertFalse(macMenuCommandEnabled(published: false, sheetCoversWindow: false))
    }

    /// The document's own Share, Move, Version history or delete alert and the Pages drawer hold
    /// New document, Search documents, Reload, Back/Forward and the sidebar toggle, exactly as a
    /// window-level sheet does: each of those would act on the page behind them.
    func testADocumentsOwnPresentationHoldsThePageCommands() {
        XCTAssertFalse(
            macDocumentCovered(sheetCoversWindow: false, editorCoversDocument: nil, documentPresentsOverPage: nil),
            "no document shell on screen is not a cover")
        XCTAssertFalse(
            macDocumentCovered(
                sheetCoversWindow: false, editorCoversDocument: false, documentPresentsOverPage: false))
        XCTAssertTrue(
            macDocumentCovered(
                sheetCoversWindow: false, editorCoversDocument: false, documentPresentsOverPage: true))
        XCTAssertTrue(
            macDocumentCovered(sheetCoversWindow: true, editorCoversDocument: nil, documentPresentsOverPage: nil))
        XCTAssertTrue(
            macDocumentCovered(
                sheetCoversWindow: false, editorCoversDocument: true, documentPresentsOverPage: false),
            "the table, column, media, source or outline cover stays")
    }
}

extension DocumentAbilities {
    fileprivate static var administrator: DocumentAbilities {
        var abilities = DocumentAbilities()
        abilities.move = true
        abilities.destroy = true
        return abilities
    }
}
