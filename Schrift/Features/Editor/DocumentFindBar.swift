import SwiftUI

/// One opening of the find bar: searching again for the same words starts it over.
struct OpenedFind: Equatable {
    let id = UUID()
    let query: String
}

/// The bar under a page opened from a search result: what was searched for, which match the page is
/// at, and the way to the others. It starts at the first match, and closing it leaves the page there.
struct DocumentFindBar: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc

    let query: String
    let blocks: [EditorBlock]
    let cardBlockIDs: Set<UUID>
    /// `deliberate` is false for the match the page opens at.
    let onScroll: (_ target: EditorScrollTarget, _ deliberate: Bool) -> Void
    let onHighlight: (FindHighlights) -> Void
    let onClose: () -> Void

    @State private var matches: [FindMatch] = []
    @State private var currentMatch: FindMatch?

    var body: some View {
        let findNext: (() -> Void)? = matches.isEmpty ? nil : { step(1) }
        let findPrevious: (() -> Void)? = matches.isEmpty ? nil : { step(-1) }
        HStack(spacing: DocsSpacing.spaceXS) {
            HStack(spacing: DocsSpacing.spaceXS) {
                Text(verbatim: "“\(query)”")
                    .foregroundStyle(theme.colors.textPrimary)
                    .lineLimit(1)
                Text(positionText)
                    .foregroundStyle(theme.colors.textSecondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .font(DocsFont.subhead)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("nativeEditor.find.position")
            Spacer(minLength: 0)
            FindStepButtons(isDisabled: matches.isEmpty, onStep: step)
            IconButton(icon: .close, label: loc[.common_close], size: .small, action: onClose)
                .accessibilityIdentifier("nativeEditor.find.close")
        }
        .padding(.leading, DocsSpacing.spaceBase)
        .padding(.trailing, DocsSpacing.space2xs)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .frame(maxWidth: 480)
        .glassEffect(.regular, in: Capsule())
        .padding(.horizontal, DocsSpacing.gutter)
        .padding(.bottom, DocsSpacing.spaceXS)
        .onChange(of: query, initial: true) { _, _ in
            matches = findMatches(in: blocks, query: query, cardBlockIDs: cardBlockIDs)
            currentMatch = nil
            go(to: 0, deliberate: false)
        }
        .onChange(of: blocks) { _, _ in
            matches = findMatches(in: blocks, query: query, cardBlockIDs: cardBlockIDs)
            let position = resolvedMatchIndex(for: currentMatch, in: matches)
            currentMatch = position.map { matches[$0] }
            onHighlight(FindHighlights(matches: matches, currentIndex: position))
        }
        // The Mac's Find Next / Previous: ⌘G and ⇧⌘G, in the Edit menu (MacMenuCommands).
        .focusedSceneValue(\.findNextInDocument, findNext)
        .focusedSceneValue(\.findPreviousInDocument, findPrevious)
    }

    private var positionText: String {
        findPositionText(
            position: matches.isEmpty ? nil : resolvedMatchIndex(for: currentMatch, in: matches) ?? 0,
            count: matches.count, loc: loc)
    }

    private func step(_ delta: Int) {
        let position = resolvedMatchIndex(for: currentMatch, in: matches)
        guard let index = steppedMatchIndex(from: position, by: delta, count: matches.count) else { return }
        go(to: index, deliberate: true)
    }

    private func go(to index: Int, deliberate: Bool) {
        guard matches.indices.contains(index) else { return }
        currentMatch = matches[index]
        onHighlight(FindHighlights(matches: matches, currentIndex: index))
        onScroll(.match(matches[index]), deliberate)
        AccessibilityNotification.Announcement(
            findPositionText(position: index, count: matches.count, loc: loc)
        ).post()
    }
}

#Preview("Find bar") {
    let blocks = ["A palette", "The palette again"].map { EditorBlock(id: UUID(), kind: .paragraph, text: $0) }
    DocumentFindBar(
        query: "palette", blocks: blocks, cardBlockIDs: [], onScroll: { _, _ in }, onHighlight: { _ in }, onClose: {}
    )
    .environment(LocalizationStore())
}
