import SwiftUI

/// The slash-command block picker, docked above the keyboard (caret-anchored
/// popovers are unreliable on iOS; this mirrors mobile Notion).
struct SlashMenuView: View {
    @Environment(\.docsTheme) private var theme
    let query: String
    /// Drops **File**, which POSTs an attachment with no offline queue. Photo is offered —
    /// a queued photo is stored on the device and uploaded by the replay.
    var isOffline: Bool = false
    /// No server id to upload against — see `SlashMenuAction.requiresImmediateUpload`.
    var isLocalDocument: Bool = false
    /// The items this editor can apply; the native editor offers fewer.
    var available: [SlashMenuItem] = allSlashMenuItems
    /// Row currently highlighted for hardware-keyboard navigation (`Up`/`Down`/`Return`).
    var highlightedIndex: Int? = nil
    var onSelect: (SlashMenuItem) -> Void

    @Environment(LocalizationStore.self) private var loc
    /// Four rows at the default text size, scaled so the menu still shows about
    /// four once the rows themselves grow.
    @ScaledMetric(relativeTo: .body) private var maxHeight: CGFloat = 4 * DocsSpacing.rowMinHeight
    /// Scales with the 20 pt body-relative icon glyph so the slot never clips it at large sizes.
    @ScaledMetric(relativeTo: .body) private var iconSlotWidth: CGFloat = 24

    /// The rows on offer: the query filter plus the File gate. Exposed so the gate is testable without hosting.
    var items: [SlashMenuItem] {
        filteredSlashItems(query: query, isOffline: isOffline, isLocalDocument: isLocalDocument, items: available)
    }

    var body: some View {
        let items = filteredSlashItems(
            query: query, isOffline: isOffline, isLocalDocument: isLocalDocument, items: available,
            titleForKey: { loc[$0] })
        let highlightedID = highlightedIndex.flatMap { items.indices.contains($0) ? items[$0].id : nil }
        // Stable container so `onChange(of: items.isEmpty)` still fires when the card hides.
        ZStack {
            if !items.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                row(item, isHighlighted: index == highlightedIndex)
                                    .id(item.id)
                            }
                        }
                    }
                    .frame(maxHeight: maxHeight)
                    .fixedSize(horizontal: false, vertical: true)
                    // A hardware arrow key can move the highlight past the visible rows.
                    .onChange(of: highlightedID) { _, id in
                        guard let id else { return }
                        proxy.scrollTo(id)
                    }
                }
                .padding(.vertical, DocsSpacing.space3xs)
                .padding(.horizontal, DocsSpacing.space3xs)
                // Glass like the formatting bar it sits directly above — the two
                // share a `GlassEffectContainer` in the editor, so they read as one
                // floating surface instead of a card stacked on a capsule.
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DocsRadius.lg))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(loc[.editor_slash_menu_a11y])
            }
        }
        .onAppear {
            announce(isEmpty: items.isEmpty, opening: true)
        }
        .onChange(of: items.isEmpty) { wasEmpty, isEmpty in
            if !wasEmpty, isEmpty {
                announce(isEmpty: true, opening: false)
            }
        }
    }

    private func row(_ item: SlashMenuItem, isHighlighted: Bool) -> some View {
        let title = loc[item.titleKey]
        return Button {
            onSelect(item)
        } label: {
            HStack(spacing: DocsSpacing.spaceSM) {
                MaterialSymbol(item.icon, size: 20)
                    .foregroundStyle(theme.colors.textSecondary)
                    .frame(width: iconSlotWidth)
                Text(title)
                    .font(DocsFont.body)
                    .foregroundStyle(theme.colors.textPrimary)
                Spacer()
            }
            .padding(.horizontal, DocsSpacing.spaceSM)
            .frame(minHeight: DocsSpacing.rowMinHeight)
            .background {
                if isHighlighted {
                    RoundedRectangle(cornerRadius: DocsRadius.md).fill(theme.colors.brandFillSubtle)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    /// VoiceOver hears the menu open ("Block type menu") and hears when the query filters
    /// down to nothing; nothing is announced if it starts hidden with zero matches.
    static func announcement(title: String, empty: String, isEmpty: Bool, opening: Bool) -> String? {
        if isEmpty {
            return opening ? nil : empty
        }
        return opening ? title : nil
    }

    private func announce(isEmpty: Bool, opening: Bool) {
        guard
            let message = Self.announcement(
                title: loc[.editor_slash_menu_a11y], empty: loc[.editor_slash_menu_empty],
                isEmpty: isEmpty, opening: opening)
        else { return }
        AccessibilityNotification.Announcement(message).post()
    }
}

#Preview {
    slashMenuPreview
}

/// The menu is glass, so it is only really legible *over something*. Both
/// previews put it over document-like text rather than a flat swatch, which is
/// the case that decides whether the translucency works.
#Preview("Dark") {
    slashMenuPreview
        .preferredColorScheme(.dark)
}

@MainActor @ViewBuilder
private var slashMenuPreview: some View {
    ZStack(alignment: .bottom) {
        VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
            ForEach(0..<12, id: \.self) { _ in
                Text("Body text the menu floats over, to check legibility.")
                    .font(DocsFont.body)
                    .foregroundStyle(DocsColor.textPrimary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding()

        VStack {
            SlashMenuView(query: "", onSelect: { _ in })
            SlashMenuView(query: "head", onSelect: { _ in })
        }
        .padding()
    }
    .background(DocsColor.surfacePage)
    .environment(LocalizationStore())
}
