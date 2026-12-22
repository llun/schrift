import XCTest

/// Search's Clear button beside "Recent searches" removes them all.
@MainActor
final class SearchClearRecentTests: XCTestCase {
    func testClearRemovesEveryRecentSearch() {
        let app = XCUIApplication()
        app.launchArguments = ["--offline-controls", "--recent-searches"]
        app.launch()
        let banner = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Offline. Opened documents are available offline")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        app.absorbFirstTouch(on: banner)
        app.buttons["Search docs.example.org"].tap()
        let recent = app.buttons["Roadmap"]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        let clear = app.buttons["Clear recent searches"]
        XCTAssertTrue(clear.exists)
        clear.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: recent)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["Meeting notes"].exists)
        XCTAssertFalse(clear.exists, "the button goes with the section")
        app.terminate()
    }
}
