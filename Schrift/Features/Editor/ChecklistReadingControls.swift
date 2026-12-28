import SwiftUI

/// The quiet line above a page whose completed items are hidden: how many, and the way back.
/// Options holds the switch itself. Kept outside checklist rows so their alignment and dense hit
/// targets remain governed entirely by EditorBlockStyle.
struct ChecklistReadingControls: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let hiddenCount: Int
    var revealFocusRequest = 0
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
        .onChange(of: revealFocusRequest) { _, _ in
            // A completion can remove the VoiceOver-focused row. Give its newly
            // hidden content a reachable destination rather than leaving focus lost.
            revealFocused = true
        }
    }

    private var count: some View {
        Text(loc.format(.editor_checklist_hidden_count, hiddenCount))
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
            loc.format(.editor_checklist_hidden_count, hiddenCount) + ". " + loc[.editor_checklist_show_completed]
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
