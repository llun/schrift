import XCTest

/// Profile's Sign out goes through one confirmation: it signs out of Schrift and of the server's
/// web session, and removes this device's cached pages and files, so one tap must not do it. The
/// server row above it is information only — it no longer raises this alert.
@MainActor
final class ProfileSignOutTests: XCTestCase {
    func testSignOutAsksFirst() {
        let app = XCUIApplication()
        app.launchArguments = ["--offline-controls"]
        app.launch()
        let banner = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Offline. Opened documents are available offline")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        app.absorbFirstTouch(on: banner)
        app.buttons["Profile"].firstMatch.tap()
        XCTAssertTrue(app.buttons["profile.theme"].waitForExistence(timeout: 5))

        // The Notifications switch saved a setting nothing read, so the row is gone.
        let notifications = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Notifications")).firstMatch
        XCTAssertFalse(notifications.exists)

        // Work offline has a section of its own, with the download below it (disabled offline).
        let download = app.buttons["profile.offlineDownload"]
        XCTAssertTrue(download.exists)
        XCTAssertFalse(download.isEnabled)

        let signOut = app.buttons["Sign out"]
        for _ in 0..<4 where !signOut.isHittable { app.swipeUp() }
        signOut.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Sign out of Schrift and docs.example.org?"].exists)
        XCTAssertTrue(alert.buttons["Sign out in both places"].exists)
        alert.buttons["Cancel"].tap()

        // Cancel closes the alert and leaves Profile as it was.
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: alert)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["profile.theme"].exists)
        app.terminate()
    }
}
