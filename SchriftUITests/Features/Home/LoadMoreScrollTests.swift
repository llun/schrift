import XCTest

/// Home's Recent list loads its next page when its end scrolls into view, not before.
@MainActor
final class LoadMoreScrollTests: XCTestCase {
    func testScrollingToTheEndOfRecentLoadsTheNextPage() {
        let app = XCUIApplication()
        app.launchArguments = ["--offline-controls", "--paged-list"]
        app.launch()
        let banner = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Offline. All documents saved on this device")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        app.absorbFirstTouch(on: banner)
        app.buttons["fixture.online"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, "the fixture is online")

        func row(_ index: Int) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Long list row \(index)")).firstMatch
        }
        XCTAssertTrue(row(20).waitForExistence(timeout: 10), "the first page is listed")
        // The end is off screen, so nothing past the first page loads yet.
        XCTAssertFalse(row(21).waitForExistence(timeout: 2), "the next page waits for the end to be seen")

        for _ in 0..<8 where !row(25).exists {
            app.swipeUp()
        }
        XCTAssertTrue(row(25).waitForExistence(timeout: 10), "scrolling to the end loads the next page")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "home-recent-after-load-more"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
    }
}
