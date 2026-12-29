import SwiftUI
import UIKit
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

    /// Each title bar button is a scene that hands an unused key back to the application, which
    /// offers it to every scene again: End on a short page closed the Mac app.
    @MainActor
    func testAnUnusedKeyPassesThroughTheScenesOnce() {
        let application = BouncingApplication()
        let plain = PlainScene(application: application)
        plain.pressesBegan([], with: nil)
        XCTAssertEqual(application.rounds, BouncingApplication.limit, "without the guard it goes round and round")

        passUnusedKeysOnOnce(from: GuardedScene.self)
        let guarded = GuardedScene(application: application)
        application.rounds = 0
        guarded.pressesBegan([], with: nil)
        XCTAssertEqual(application.rounds, 1)
        guarded.pressesBegan([], with: nil)
        XCTAssertEqual(application.rounds, 2, "the next key passes on too")
    }

    #if targetEnvironment(macCatalyst)
        /// macOS sizes the title bar item from its host, so a wrong size hides the buttons or cuts them.
        @MainActor
        func testTheTitleBarHostIsAsLargeAsItsButtons() throws {
            let suiteName = "MacTitleBarTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let buttons = HStack(spacing: DocsSpacing.spaceXS) {
                ToolbarIcon(.edit)
                ToolbarIcon(.share)
                Menu {
                    Button("Pin") {}
                } label: {
                    ToolbarIcon(.more_horiz)
                }
                .menuIndicator(.hidden)
                .menuStyle(.button)
                .buttonStyle(.plain)
            }
            let host = UIHostingController(
                rootView: MacTitleBarHost { buttons }.environment(LocalizationStore(userDefaults: defaults)))
            host.safeAreaRegions = []

            let size = host.sizeThatFits(in: CGSize(width: 1000, height: 1000))

            XCTAssertEqual(size.width, 3 * 32 + 2 * DocsSpacing.spaceXS, accuracy: 0.5)
            XCTAssertEqual(size.height, 32, accuracy: 0.5)
        }

        @MainActor
        func testTheMacAppGuardsItsWindowScenes() throws {
            let method = try XCTUnwrap(
                class_getInstanceMethod(UIWindowScene.self, #selector(UIResponder.pressesBegan(_:with:))))
            XCTAssertNotNil(imp_getBlock(method_getImplementation(method)), "the app's guard, not UIKit's own method")
        }
    #endif
}

@MainActor
private class PlainScene: UIResponder {
    let application: BouncingApplication
    init(application: BouncingApplication) {
        self.application = application
        super.init()
        application.scene = self
    }
    // UIKit's own version does not pass on an empty press.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        application.pressesBegan(presses, with: event)
    }
}

private final class GuardedScene: PlainScene {}

@MainActor
private final class BouncingApplication: UIResponder {
    static let limit = 5
    weak var scene: UIResponder?
    var rounds = 0
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        rounds += 1
        if rounds < Self.limit { scene?.pressesBegan(presses, with: event) }
    }
}
