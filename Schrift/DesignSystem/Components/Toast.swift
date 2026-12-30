import SwiftUI

/// A transient confirmation that something happened — "Link copied" and the
/// like.
///
/// One of the handoff's four feedback registers, and the narrowest: a toast
/// only ever *confirms*, never asks or warns. Anything the user must act on is
/// an alert, anything persistent is a callout or a banner. Its optional action
/// is the one exception, and it is still only a confirmation: the thing already
/// happened, and the button merely goes there, or takes it back.
///
/// Presented with `.toast(_:)` rather than constructed directly.
struct Toast: View {
    @Environment(\.docsTheme) private var theme
    let message: String
    var actionLabel: String? = nil
    var action: (@MainActor () -> Void)? = nil

    var body: some View {
        HStack(spacing: DocsSpacing.spaceSM) {
            Text(message)
                .font(DocsFont.footnote.weight(.semibold))
                .foregroundStyle(theme.colors.textPrimary)
                // Beside a button the message holds a page title, which can be any length; what
                // happened to it is at the end.
                .lineLimit(action == nil ? nil : 2)
                .truncationMode(.middle)
            if let actionLabel, let action {
                // A closure literal, not the stored value: it inherits this view's isolation,
                // where handing over a `@MainActor` function as `() -> Void` does not.
                Button(actionLabel) { action() }
                    .withoutMacButtonBezel()
                    .font(DocsFont.footnote.weight(.semibold))
                    .foregroundStyle(theme.colors.textBrand)
                    // A 44 pt target inside a pill that is shorter than that.
                    .frame(minWidth: DocsSpacing.rowMinHeight, minHeight: DocsSpacing.rowMinHeight)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, DocsSpacing.spaceBase)
        .padding(.vertical, action == nil ? DocsSpacing.spaceSM : DocsSpacing.space3xs)
        // Floats over content, so it is glass — same rule as the editor's
        // formatting bar.
        .glassEffect(.regular, in: Capsule())
        // The button is the only thing here to reach, and a container that swallowed it would
        // make a toast nobody can act on.
        .accessibilityElement(children: action == nil ? .combine : .contain)
        .accessibilityAddTraits(action == nil ? .isStaticText : [])
    }
}

/// What a screen shows in its toast slot. `nil` means nothing is showing.
///
/// Carries an `id` so re-copying the *same* text still re-triggers the
/// presentation — without it, setting an identical message would look like no
/// change at all and the toast would never reappear.
struct ToastMessage: Equatable, Identifiable {
    let id = UUID()
    let text: String
    /// A toast that offers to go somewhere keeps itself on screen long enough to press.
    var actionLabel: String? = nil
    var action: (@MainActor () -> Void)? = nil
    /// Long enough to read four or five words, short enough not to sit in the
    /// way. The handoff specifies ~2s; a toast with an action has to wait for the finger.
    let duration: Duration

    init(
        _ text: String, actionLabel: String? = nil, duration: Duration? = nil,
        action: (@MainActor () -> Void)? = nil
    ) {
        self.text = text
        self.actionLabel = actionLabel
        self.action = action
        self.duration = duration ?? (action == nil ? .seconds(2) : .seconds(5))
    }

    /// Identity, not contents: every toast is a new presentation, even when it repeats the last
    /// one's words.
    static func == (lhs: ToastMessage, rhs: ToastMessage) -> Bool { lhs.id == rhs.id }
}

extension View {
    /// Presents a toast above this view, auto-dismissing after a moment.
    ///
    /// The binding is cleared by the timer, so a caller only ever *sets* it —
    /// no dismissal bookkeeping at the call site.
    /// - Parameter bottomInset: extra clearance above the bottom edge, for a
    ///   screen that already floats something there. The editor's formatting bar
    ///   lives in a `safeAreaInset` *inside* its canvas, which this overlay sits
    ///   outside of, so without this the toast lands on top of it mid-edit.
    func toast(_ message: Binding<ToastMessage?>, bottomInset: CGFloat = 0) -> some View {
        modifier(ToastPresenter(message: message, bottomInset: bottomInset))
    }
}

private struct ToastPresenter: ViewModifier {
    @Environment(\.docsTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var message: ToastMessage?
    let bottomInset: CGFloat

    func body(content: Content) -> some View {
        content
            // One light tap as a toast arrives, and none as it leaves: the pill sits at the edge
            // of the screen where it is easy to miss. Not gated on Reduce Motion — that setting
            // is about movement, and this carries no motion.
            .sensoryFeedback(.impact(weight: .light), trigger: message?.id) { _, new in new != nil }
            .overlay(alignment: .bottom) {
                // The animation lives on the container, outside the conditional: a modifier
                // inside `if let` is not in the hierarchy yet when the toast is inserted and is
                // already gone when it is removed, so neither would animate.
                ZStack {
                    if let message {
                        Toast(
                            message: message.text, actionLabel: message.actionLabel, action: message.action
                        )
                        .padding(.bottom, DocsSpacing.spaceLG + bottomInset)
                        // Slides up normally; under Reduce Motion it only crossfades.
                        .transition(DocsMotion.toastTransition(reduceMotion: reduceMotion))
                        .id(message.id)
                        .task(id: message.id) {
                            // Spoken, not just labelled: the toast dismisses
                            // itself in seconds and never takes focus, so a
                            // VoiceOver user would otherwise never learn the
                            // copy happened at all. Re-posted per message id, so
                            // a repeated copy is announced again.
                            AccessibilityNotification.Announcement(message.text).post()
                            try? await Task.sleep(for: message.duration)
                            guard !Task.isCancelled else { return }
                            self.message = nil
                        }
                    }
                }
                .animation(DocsMotion.toastAnimation(reduceMotion: reduceMotion), value: message?.id)
            }
    }
}

#Preview {
    toastPreview
}

#Preview("Dark") {
    toastPreview
        .preferredColorScheme(.dark)
}

@MainActor @ViewBuilder
private var toastPreview: some View {
    // Over content, since the pill is glass and only reads properly against
    // something.
    ZStack {
        VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
            ForEach(0..<14, id: \.self) { _ in
                Text("Document text the toast floats over.")
                    .font(DocsFont.body)
                    .foregroundStyle(DocsColor.textPrimary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding()

        Toast(message: "Link copied")
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, DocsSpacing.spaceLG)
    }
    .background(DocsColor.surfacePage)
}
