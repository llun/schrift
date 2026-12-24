import SwiftUI

extension View {
    /// Announces a non-empty message to VoiceOver when this view appears or the message changes,
    /// for notices and errors that appear without taking focus. The same text is not spoken again
    /// within `announcementRepeatInterval`, so a lasting notice (offline, an error banner) is not
    /// re-read each time its tab or screen comes back. An error the user can cause again by
    /// retrying passes a short `repeatInterval`, or the second failure would be silent. On a tab,
    /// where that would re-read the error on every return, put this on a view that outlives the
    /// error and pass nil while there is none: a message that went away is spoken when it returns.
    func announcedToVoiceOver(
        _ message: String?, repeatInterval: TimeInterval = announcementRepeatInterval
    ) -> some View {
        modifier(VoiceOverAnnouncementModifier(message: message, repeatInterval: repeatInterval))
    }
}

/// shortcut: on a view removed with its notice, a repeat is judged by time only, so a notice that
/// clears and returns within the interval is not re-read; see `announcedToVoiceOver` for the ways out.
let announcementRepeatInterval: TimeInterval = 60

/// Whether `message` should be spoken now, given when each text was last announced.
func shouldAnnounce(
    _ message: String?, lastAnnounced: [String: Date], now: Date,
    repeatInterval: TimeInterval = announcementRepeatInterval
) -> Bool {
    guard let message, !message.isEmpty else { return false }
    guard let last = lastAnnounced[message] else { return true }
    return now.timeIntervalSince(last) >= repeatInterval
}

/// When each text was last spoken. Internal for tests.
@MainActor var lastAnnounced: [String: Date] = [:]

private struct VoiceOverAnnouncementModifier: ViewModifier {
    let message: String?
    let repeatInterval: TimeInterval

    func body(content: Content) -> some View {
        content
            .onAppear { announce(message) }
            .onChange(of: message) { old, new in
                if new == nil, let old { lastAnnounced[old] = nil }
                announce(new)
            }
    }

    private func announce(_ message: String?) {
        let now = Date()
        guard let message,
            shouldAnnounce(message, lastAnnounced: lastAnnounced, now: now, repeatInterval: repeatInterval)
        else { return }
        lastAnnounced[message] = now
        AccessibilityNotification.Announcement(message).post()
    }
}
