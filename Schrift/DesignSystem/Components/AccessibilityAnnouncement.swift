import SwiftUI

extension View {
    /// Announces a non-empty message to VoiceOver when this view appears or the
    /// message changes, for notices and errors that appear without taking focus.
    func announcedToVoiceOver(_ message: String?) -> some View {
        modifier(VoiceOverAnnouncementModifier(message: message))
    }
}

private struct VoiceOverAnnouncementModifier: ViewModifier {
    let message: String?

    func body(content: Content) -> some View {
        content
            .onAppear {
                announce(message)
            }
            .onChange(of: message) { _, newValue in
                announce(newValue)
            }
    }

    private func announce(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        AccessibilityNotification.Announcement(message).post()
    }
}
