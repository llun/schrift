import XCTest

@testable import Schrift

/// The Mac title bar's decisions, taken as arguments so they run on the iOS test host.
final class MacTitleBarTests: XCTestCase {
    func testTheSidebarToggleFollowsTheSidebar() {
        XCTAssertEqual(macSidebarToggleSlot(isMac: true, sidebarVisible: true), .sidebar)
        XCTAssertEqual(macSidebarToggleSlot(isMac: true, sidebarVisible: false), .detail)
        XCTAssertEqual(macSidebarToggleSlot(isMac: false, sidebarVisible: true), .none)
        XCTAssertEqual(macSidebarToggleSlot(isMac: false, sidebarVisible: false), .none)
    }

    /// The Mac sidebar already lists the pages tree, so its toolbar button is for the collapsed
    /// sidebar only. iPhone and iPad have no sidebar to duplicate.
    func testThePagesTreeButtonIsHiddenWhileTheMacSidebarIsOpen() {
        XCTAssertFalse(macShowsPagesTreeButton(isMac: true, sidebarVisible: true))
        XCTAssertTrue(macShowsPagesTreeButton(isMac: true, sidebarVisible: false))
        XCTAssertTrue(macShowsPagesTreeButton(isMac: false, sidebarVisible: true))
        XCTAssertTrue(macShowsPagesTreeButton(isMac: false, sidebarVisible: false))
    }

    /// The Mac sidebar's titlebar carries the toggle and the create action, not the app name.
    func testTheMacSidebarDropsItsNavigationTitle() {
        XCTAssertEqual(macSidebarNavigationTitle("Schrift", isMac: true), "")
        XCTAssertEqual(macSidebarNavigationTitle("Schrift", isMac: false), "Schrift")
    }

    /// Words typed but not sent yet showed "Save" on the page and "Saved" in the title bar.
    func testTheTitleBarNeverSaysSavedWhileThePageOffersSave() {
        let status = nativeSaveStatusDisplay(
            hasUnsentEdits: true, saveState: .saved, hasConflict: false, hasUnsavedLocalContent: true,
            connectionDown: false)
        XCTAssertEqual(status, .save)
        XCTAssertEqual(macTitleBarStatus(status), .editor_sync_edited_just_now)
        XCTAssertEqual(macTitleBarStatus(.saving), .editor_saving)
        XCTAssertEqual(macTitleBarStatus(.saved), .editor_saved)
        XCTAssertEqual(macTitleBarStatus(.savedOnDevice), .editor_sync_saved_on_device)
        XCTAssertEqual(macTitleBarStatus(.retry), .editor_save_failed)
        XCTAssertNil(macTitleBarStatus(.none), "reading keeps the sync caption")
    }

    /// The Mac title bar's chrome is neutral; the brand tint stays for the selected (Done) state
    /// and on iPhone and iPad.
    func testTheMacTitleBarIsNeutralExceptForTheSelectedState() {
        XCTAssertTrue(usesNeutralToolbarTint(isMac: true))
        XCTAssertFalse(usesNeutralToolbarTint(isMac: true, isSelected: true))
        XCTAssertFalse(usesNeutralToolbarTint(isMac: false))
        XCTAssertFalse(usesNeutralToolbarTint(isMac: false, isSelected: true))
    }
}
