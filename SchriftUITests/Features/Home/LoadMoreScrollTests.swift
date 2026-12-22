import XCTest

/// Home's Recent, Shared and Search load their next page when the list end scrolls into view,
/// not before.
@MainActor
final class LoadMoreScrollTests: XCTestCase {
    func testScrollingToTheEndOfRecentLoadsTheNextPage() {
        let app = launchOnlinePagedList()
        XCTAssertTrue(row(20, in: app).waitForExistence(timeout: 10), "the first page is listed")
        // The end is off screen, so nothing past the first page loads yet.
        XCTAssertFalse(row(21, in: app).waitForExistence(timeout: 2), "the next page waits for the end to be seen")

        scrollToRow(25, in: app)
        XCTAssertTrue(row(25, in: app).waitForExistence(timeout: 10), "scrolling to the end loads the next page")
        attachScreenshot(named: "home-recent-after-load-more", of: app)
        app.terminate()
    }

    func testScrollingToTheEndOfSharedLoadsTheNextPage() {
        let app = launchOnlinePagedList()
        app.tabBars.buttons["Shared"].tap()
        XCTAssertTrue(row(20, in: app).waitForExistence(timeout: 10), "the first page is listed")
        XCTAssertFalse(row(21, in: app).waitForExistence(timeout: 2), "the next page waits for the end to be seen")

        scrollToRow(25, in: app)
        XCTAssertTrue(row(25, in: app).waitForExistence(timeout: 10), "scrolling to the end loads the next page")
        attachScreenshot(named: "shared-after-load-more", of: app)
        app.terminate()
    }

    func testScrollingToTheEndOfSearchResultsLoadsTheNextPage() {
        let app = launchOnlinePagedList()
        app.buttons["Search docs.example.org"].tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("row")
        // Home's rows stay in the tree under the pushed Search screen, so only a hittable row is Search's.
        let searchRow = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Long list row 3"))
                    .allElementsBoundByIndex.contains { $0.isHittable }
            }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [searchRow], timeout: 10), .completed, "Search lists the first page")
        XCTAssertFalse(row(21, in: app).waitForExistence(timeout: 2), "the next page waits for the end to be seen")

        scrollToRow(25, in: app)
        XCTAssertTrue(row(25, in: app).waitForExistence(timeout: 10), "scrolling to the end loads the next page")
        attachScreenshot(named: "search-after-load-more", of: app)
        app.terminate()
    }

    // MARK: - Helpers

    /// Launches the fixture on the paged list and takes it online, as every test here needs.
    private func launchOnlinePagedList() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--offline-controls", "--paged-list"]
        app.launch()
        let banner = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Offline. Opened documents are available offline")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        app.absorbFirstTouch(on: banner)
        app.buttons["fixture.online"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, "the fixture is online")
        return app
    }

    /// A row of the fixture's paged list, by its title prefix.
    private func row(_ index: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Long list row \(index)")).firstMatch
    }

    private func scrollToRow(_ index: Int, in app: XCUIApplication) {
        for _ in 0..<8 where !row(index, in: app).exists {
            app.swipeUp()
        }
    }

    private func attachScreenshot(named name: String, of app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
