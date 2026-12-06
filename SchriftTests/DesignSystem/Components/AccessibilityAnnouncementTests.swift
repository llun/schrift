import XCTest

@testable import Schrift
@testable import SchriftCore

final class AccessibilityAnnouncementTests: XCTestCase {
    /// A lasting notice is spoken once, not again each time its screen comes back; new text is
    /// spoken at once, and the same text again after the interval.
    func testTheSameNoticeIsNotRepeatedWithinTheInterval() {
        let start = Date(timeIntervalSince1970: 1_000)
        let spoken = ["Offline. All documents saved on this device": start]
        XCTAssertFalse(
            shouldAnnounce("Offline. All documents saved on this device", lastAnnounced: spoken, now: start + 5))
        XCTAssertTrue(shouldAnnounce("Couldn't load documents", lastAnnounced: spoken, now: start + 5))
        XCTAssertTrue(
            shouldAnnounce(
                "Offline. All documents saved on this device", lastAnnounced: spoken,
                now: start + announcementRepeatInterval))
        XCTAssertFalse(shouldAnnounce(nil, lastAnnounced: [:], now: start))
        XCTAssertFalse(shouldAnnounce("", lastAnnounced: [:], now: start))
    }
}
