import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

final class AccessibilityAnnouncementTests: XCTestCase {
    /// A lasting notice is spoken once, not again each time its screen comes back; new text is
    /// spoken at once, and the same text again after the interval.
    func testTheSameNoticeIsNotRepeatedWithinTheInterval() {
        let start = Date(timeIntervalSince1970: 1_000)
        let spoken = ["Offline. Opened documents are available offline": start]
        XCTAssertFalse(
            shouldAnnounce("Offline. Opened documents are available offline", lastAnnounced: spoken, now: start + 5))
        XCTAssertTrue(shouldAnnounce("Couldn't load documents", lastAnnounced: spoken, now: start + 5))
        XCTAssertTrue(
            shouldAnnounce(
                "Offline. Opened documents are available offline", lastAnnounced: spoken,
                now: start + announcementRepeatInterval))
        XCTAssertTrue(
            shouldAnnounce(
                "Offline. Opened documents are available offline", lastAnnounced: spoken, now: start + 5,
                repeatInterval: 1), "an error the user caused again by retrying")
        XCTAssertFalse(shouldAnnounce(nil, lastAnnounced: [:], now: start))
        XCTAssertFalse(shouldAnnounce("", lastAnnounced: [:], now: start))
    }

    /// A list that outlives its error forgets the text once the error clears, so a retry that fails
    /// the same way is spoken again at once.
    @MainActor func testAMessageThatWentAwayIsForgotten() async throws {
        let text = "Couldn't load \(UUID().uuidString)"
        let host = UIHostingController(rootView: Color.clear.announcedToVoiceOver(text))
        let window = try makeTestWindow()
        window.rootViewController = host
        window.isHidden = false
        await waitUntil { lastAnnounced[text] != nil }
        XCTAssertNotNil(lastAnnounced[text])
        host.rootView = Color.clear.announcedToVoiceOver(nil)
        await waitUntil { lastAnnounced[text] == nil }
        XCTAssertNil(lastAnnounced[text])
        window.isHidden = true
    }
}
