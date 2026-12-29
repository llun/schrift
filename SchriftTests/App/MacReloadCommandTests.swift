import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// The Mac's reload affordances: View > Reload (⌘R) and the error line's Try again.
final class MacReloadCommandTests: XCTestCase {
    func testReloadIsOfferedOnlyByTheScreenOnScreenAndNotWhileLoading() {
        var runs = 0
        let reload = { runs += 1 }

        XCTAssertNil(
            reloadAction(isOnScreen: false, isLoading: false, reload: reload), "a screen behind is not reloaded")
        XCTAssertNil(reloadAction(isOnScreen: true, isLoading: true, reload: reload), "one load at a time")
        XCTAssertNil(reloadAction(isOnScreen: false, isLoading: true, reload: reload))
        reloadAction(isOnScreen: true, isLoading: false, reload: reload)?()
        XCTAssertEqual(runs, 1)
    }

    func testAFailedListLoadLosesThePullGestureOnTheMacAndOffersTheLoadAgain() {
        XCTAssertEqual(
            loadErrorPresentation(for: .home_error_load, mac: true),
            LoadErrorPresentation(textKey: .mac_home_error_load, canRetry: true))
        XCTAssertEqual(
            loadErrorPresentation(for: .share_error_load, mac: true),
            LoadErrorPresentation(textKey: .mac_share_error_load, canRetry: true))
        XCTAssertEqual(
            loadErrorPresentation(for: .shared_error_load, mac: true),
            LoadErrorPresentation(textKey: .shared_error_load, canRetry: true))
        XCTAssertEqual(
            loadErrorPresentation(for: .recently_deleted_error, mac: true),
            LoadErrorPresentation(textKey: .recently_deleted_error, canRetry: true))
        // Other errors keep their wording and offer nothing: reloading does not fix a failed search,
        // failed create or failed role change.
        for key in [L10nKey.home_error_search, .home_error_create, .share_error_invite] {
            XCTAssertEqual(
                loadErrorPresentation(for: key, mac: true),
                LoadErrorPresentation(textKey: key, canRetry: false), key.rawValue)
        }
    }

    func testTouchPlatformsKeepThePullGestureWordingAndRetryNothing() {
        for key in [L10nKey.home_error_load, .share_error_load] {
            XCTAssertEqual(
                loadErrorPresentation(for: key, mac: false),
                LoadErrorPresentation(textKey: key, canRetry: false), key.rawValue)
        }
    }

    func testTheMacWordingNamesNoPullGestureAndTheMenuSaysReload() {
        for key in [L10nKey.mac_home_error_load, .mac_share_error_load] {
            XCTAssertNil(
                Strings_en.table[key]?.range(of: "pull", options: .caseInsensitive),
                "\(key.rawValue) still names a gesture the Mac has no equivalent of")
        }
        XCTAssertEqual(Strings_en.table[.mac_reload], "Reload")
    }

    #if targetEnvironment(macCatalyst)
        /// Lives here because CI's Mac run takes a fixed list of classes and this one is on it.
        @MainActor func testOnlyTheMenuBarLosesTheSystemsDuplicateAndMove() {
            let menuBar = RecordingMenuBuilder(system: .main)
            MacMenuDelegate().buildMenu(with: menuBar)
            XCTAssertEqual(menuBar.removed, ["duplicate:", "move:"])

            let contextMenu = RecordingMenuBuilder(system: .context)
            MacMenuDelegate().buildMenu(with: contextMenu)
            XCTAssertEqual(contextMenu.removed, [])
        }
    #endif
}

#if targetEnvironment(macCatalyst)
    /// Records the commands taken out of a menu; UIKit hands out no builder of its own to tests.
    private final class RecordingMenuBuilder: NSObject, UIMenuBuilder {
        let system: UIMenuSystem
        var removed: [String] = []

        init(system: UIMenuSystem) { self.system = system }

        func __removeCommand(forAction action: Selector, propertyList: Any?) {
            removed.append(NSStringFromSelector(action))
        }

        func menu(for identifier: UIMenu.Identifier) -> UIMenu? { nil }
        func action(for identifier: UIAction.Identifier) -> UIAction? { nil }
        func __command(forAction action: Selector, propertyList: Any?) -> UICommand? { nil }
        func replace(menu: UIMenu.Identifier, with replacement: UIMenu) {}
        func replaceChildren(ofMenu: UIMenu.Identifier, from: ([UIMenuElement]) -> [UIMenuElement]) {}
        func insertSibling(_ sibling: UIMenu, beforeMenu: UIMenu.Identifier) {}
        func insertSibling(_ sibling: UIMenu, afterMenu: UIMenu.Identifier) {}
        func insertChild(_ child: UIMenu, atStartOfMenu: UIMenu.Identifier) {}
        func insertChild(_ child: UIMenu, atEndOfMenu: UIMenu.Identifier) {}
        func remove(menu: UIMenu.Identifier) {}
        func remove(action: UIAction.Identifier) {}
        func replace(menu: UIMenu.Identifier, with elements: [UIMenuElement]) {}
        func replace(action: UIAction.Identifier, with elements: [UIMenuElement]) {}
        func __replaceCommand(forAction: Selector, propertyList: Any?, with: [UIMenuElement]) {}
        func insertElements(_ elements: [UIMenuElement], beforeMenu: UIMenu.Identifier) {}
        func insertElements(_ elements: [UIMenuElement], afterMenu: UIMenu.Identifier) {}
        func insertElements(_ elements: [UIMenuElement], beforeAction: UIAction.Identifier) {}
        func insertElements(_ elements: [UIMenuElement], afterAction: UIAction.Identifier) {}
        func __insert(_ elements: [UIMenuElement], beforeCommandForAction: Selector, propertyList: Any?) {}
        func __insert(_ elements: [UIMenuElement], afterCommandForAction: Selector, propertyList: Any?) {}
        func insertElements(_ elements: [UIMenuElement], atStartOfMenu: UIMenu.Identifier) {}
        func insertElements(_ elements: [UIMenuElement], atEndOfMenu: UIMenu.Identifier) {}
    }
#endif
