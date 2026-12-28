import SwiftUI

/// The quiet line above a page whose completed items are hidden: how many, and the way back.
/// Options holds the switch itself. Kept outside checklist rows so their alignment and dense hit
/// targets remain governed entirely by EditorBlockStyle.
struct ChecklistReadingControls: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let hiddenCount: Int
    /// Cleared once VoiceOver has been sent here, so the line coming back later does not take focus again.
    var revealFocusRequest: Binding<Bool> = .constant(false)
    let onShow: () -> Void
    @Environment(LocalizationStore.self) private var loc
    @AccessibilityFocusState(for: .voiceOver) private var revealFocused: Bool

    var body: some View {
        Group {
            if rowUsesStackedLayout(dynamicTypeSize) {
                VStack(alignment: .leading, spacing: 0) {
                    count
                    show
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: DocsSpacing.spaceXS) {
                    count
                    Spacer(minLength: 0)
                    show
                }
            }
        }
        .task(id: revealFocusRequest.wrappedValue) {
            // A completion can remove the VoiceOver-focused row. Give its newly
            // hidden content a reachable destination rather than leaving focus lost. That
            // completion may be what brought this line in, so it is given time to be there.
            guard revealFocusRequest.wrappedValue, (try? await Task.sleep(for: .milliseconds(100))) != nil
            else { return }
            revealFocused = true
            revealFocusRequest.wrappedValue = false
        }
    }

    private var countText: String {
        loc.plural(hiddenCount, one: .editor_checklist_hidden_count_one, other: .editor_checklist_hidden_count)
    }

    private var count: some View {
        Text(countText)
            .font(DocsFont.footnote)
            .foregroundStyle(theme.colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var show: some View {
        Button(action: onShow) {
            Text(loc[.editor_checklist_show_completed])
                .font(DocsFont.footnote.weight(.semibold))
                .foregroundStyle(theme.colors.textBrand)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: DocsSpacing.rowMinHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("checklist.showCompleted")
        .accessibilityLabel(
            countText + ". " + loc[.editor_checklist_show_completed]
        )
        .accessibilityFocused($revealFocused)
    }
}

#Preview("Completed checklist — Accessibility") {
    ChecklistReadingControls(hiddenCount: 12) {}
        .padding()
        .environment(LocalizationStore())
        .environment(\.dynamicTypeSize, .accessibility3)
}

#Preview("Completed checklist") {
    ChecklistReadingControls(hiddenCount: 1) {}
        .padding()
        .environment(LocalizationStore())
}
