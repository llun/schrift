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
}
