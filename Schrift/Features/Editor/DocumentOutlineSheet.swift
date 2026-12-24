import SwiftUI

/// A request for the visible canvas to scroll somewhere, made by the outline sheet.
///
/// The reading surface and the editing canvas each own their own `ScrollViewReader`, so the sheet
/// cannot reach either proxy. It hands the editor one of these instead, and whichever canvas is on
/// screen scrolls when it changes. The `token` makes asking for the same target twice (stepping
/// from a match, scrolling away, stepping back) a new request rather than an equal value that
/// `onChange` would swallow.
struct DocumentScrollRequest: Equatable {
    let target: EditorScrollTarget
    let token: Int

    /// The request that follows `previous` and asks for `target`.
    static func following(_ previous: DocumentScrollRequest?, target: EditorScrollTarget) -> DocumentScrollRequest {
        DocumentScrollRequest(target: target, token: (previous?.token ?? 0) + 1)
    }
}

/// The outline popover's size, and the rule that picks it over the sheet.
enum DocumentOutlineLayout {
    static let popoverWidth: CGFloat = 320
    static let popoverHeight: CGFloat = 440
    /// The Mac and iPad open a popover beside the page: a sheet there is a centred form that covers
    /// the match being stepped to. By device, not width, so resizing never rebuilds the page;
    /// a narrow iPad window turns the popover into the half-height sheet iPhone has.
    static func usesPopover(isMac: Bool, isPad: Bool) -> Bool { isMac || isPad }
}

/// "In this document": the open document's headings as a tappable outline, with find.
///
/// Separate from the Pages drawer, which is about the *other* pages. Tapping a heading scrolls the
/// editor there and closes the sheet. Typing in the find field shows "2 of 5" with previous/next
/// buttons that scroll to each matching block while the sheet stays up, and badges every heading
/// whose section holds matches with how many. All the rules live in `DocumentOutline.swift`.
struct DocumentOutlineSheet: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalizationStore.self) private var loc

    /// The document's title, listed first as the way back to the top.
    let documentTitle: String
    /// The document's blocks as they are now, so the outline follows edits and live changes.
    let blocks: [EditorBlock]
    /// Takes keyboard focus in the find field as the sheet appears (the Command-F route).
    var focusesFind = false
    /// Scrolls the editor's visible canvas to a target.
    let onScroll: (EditorScrollTarget) -> Void
    /// Jumps to a tapped heading. Separate from `onScroll` because it is a deliberate jump, which
    /// VoiceOver follows. Falls back to a plain scroll.
    var onSelectHeading: ((UUID) -> Void)?
    /// Follows the query's first match as it is typed; falls back to `onScroll`. The native
    /// editor only scrolls here: a match inside a column opens its editor on a deliberate step.
    var onQueryMatch: ((EditorScrollTarget) -> Void)?
    /// Tints the match the stepper is on in the text, or clears the tint with nil (B4): on every
    /// step, on a new query, and nil when find closes or the text it marks is edited.
    var onHighlight: ((FindMatch?) -> Void)?

    @State private var query = ""
    /// The match the stepper is on. An id rather than an index so an edit that adds or removes
    /// matches elsewhere does not slide the position onto a different block.
    @State private var currentMatchID: UUID?

    private var isFinding: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let matches = findMatchingBlockIDs(in: blocks, query: query)
        let items = buildOutline(blocks: blocks, matchingBlockIDs: matches)
        let position: Int? = currentMatchID.flatMap { matches.firstIndex(of: $0) } ?? (matches.isEmpty ? nil : 0)
        let findNext: (() -> Void)? = isFinding ? { step(1, matches: matches, from: position) } : nil
        let findPrevious: (() -> Void)? = isFinding ? { step(-1, matches: matches, from: position) } : nil
        VStack(spacing: 0) {
            SheetHeader(title: loc[.outline_title], closeLabel: loc[.common_close], onClose: { dismiss() })

            SearchField(
                text: $query, placeholder: loc[.outline_find_placeholder], autoFocus: focusesFind,
                // On the Mac and the iPad, Return steps to the next match. On the iPhone it puts the
                // keyboard away, which is what uncovers the marked word.
                onSubmit: DocsPlatform.returnActs ? { step(1, matches: matches, from: position) } : nil
            )
            .padding(.horizontal, DocsSpacing.gutter)

            if isFinding {
                matchStepper(matches: matches, position: position)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    titleRow
                    ForEach(items) { item in
                        headingRow(item)
                    }
                    if items.isEmpty && !isFinding {
                        Text(loc[.outline_empty])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.textTertiary)
                            .padding(.horizontal, DocsSpacing.gutter)
                            .padding(.vertical, DocsSpacing.spaceSM)
                    }
                }
                .padding(.top, DocsSpacing.spaceXS)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(theme.colors.surfacePage)
        .presentationBackground(theme.colors.surfacePage)
        .onChange(of: query) { _, _ in
            // A new query starts at its first match, and the canvas behind follows so "1 of 5" is
            // true of what is on screen.
            let found = findMatchingBlockIDs(in: blocks, query: query)
            currentMatchID = found.first
            if let first = found.first { (onQueryMatch ?? onScroll)(.block(first)) }
            announceMatch(position: found.isEmpty ? nil : 0, count: found.count)
            // Every query re-tints, not only one that moved to another block: typing on in the same
            // block lengthens the match, and the tint has to follow the query.
            publishHighlight()
        }
        .onChange(of: blocks) { _, _ in
            // The text was edited (or a peer's change arrived) and the words under the tint are not
            // the ones it marked: it goes until the reader picks a match again.
            onHighlight?(nil)
        }
        .onAppear { publishHighlight() }
        .onDisappear { onHighlight?(nil) }
        // The Mac's Find Next / Previous: ⌘G and ⇧⌘G, in the Edit menu (MacMenuCommands).
        .focusedSceneValue(\.findNextInDocument, findNext)
        .focusedSceneValue(\.findPreviousInDocument, findPrevious)
    }

    /// Tints the match the stepper is on (or the first one, before a step): find scrolls to a
    /// match *and* marks the word, so the reader is not left hunting for it in the block.
    private func publishHighlight() {
        guard let onHighlight else { return }
        onHighlight(findHighlight(in: blocks, query: query, matching: currentMatchID))
    }

    // MARK: - Find

    private func matchStepper(matches: [UUID], position: Int?) -> some View {
        HStack(spacing: DocsSpacing.spaceXS) {
            Text(
                matches.isEmpty
                    ? loc[.outline_no_matches]
                    : loc.format(.outline_match_position, (position ?? 0) + 1, matches.count)
            )
            .font(DocsFont.footnote)
            .foregroundStyle(theme.colors.textSecondary)
            .monospacedDigit()

            Spacer(minLength: DocsSpacing.spaceXS)

            // No up-chevron glyph in the bundled icon font; the down chevron turned over is one.
            IconButton(
                icon: .expand_more, label: loc[.outline_previous], size: .small, isDisabled: matches.isEmpty,
                action: { step(-1, matches: matches, from: position) }
            )
            .rotationEffect(.degrees(180))
            IconButton(
                icon: .expand_more, label: loc[.outline_next], size: .small, isDisabled: matches.isEmpty,
                action: { step(1, matches: matches, from: position) }
            )
        }
        .padding(.horizontal, DocsSpacing.gutter)
        .padding(.top, DocsSpacing.space3xs)
    }

    private func step(_ delta: Int, matches: [UUID], from position: Int?) {
        guard let index = steppedMatchIndex(from: position, by: delta, count: matches.count) else { return }
        currentMatchID = matches[index]
        // Re-tint on every step: one match wraps back onto itself, and an edit cleared the last tint.
        publishHighlight()
        onScroll(.block(matches[index]))
        announceMatch(position: index, count: matches.count)
    }

    /// Focus stays on the Previous/Next button (or the field), so say which match the canvas is on.
    private func announceMatch(position: Int?, count: Int) {
        guard isFinding else { return }
        let text = position.map { loc.format(.outline_match_position, $0 + 1, count) } ?? loc[.outline_no_matches]
        AccessibilityNotification.Announcement(text).post()
    }

    // MARK: - Rows

    private var titleRow: some View {
        let trimmed = documentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return Button {
            onScroll(.header)
            dismiss()
        } label: {
            Text(trimmed.isEmpty ? loc[.common_untitled] : trimmed)
                .font(DocsFont.headline)
                .foregroundStyle(theme.colors.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, DocsSpacing.gutter)
                .frame(maxWidth: .infinity, minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func headingRow(_ item: OutlineItem) -> some View {
        let hasMatches = item.matchCount > 0
        return Button {
            if let onSelectHeading {
                onSelectHeading(item.blockID)
            } else {
                onScroll(.block(item.blockID))
            }
            dismiss()
        } label: {
            HStack(spacing: DocsSpacing.spaceXS) {
                Text(item.title)
                    .font(headingFont(level: item.level))
                    .foregroundStyle(headingColor(level: item.level, hasMatches: hasMatches))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: DocsSpacing.spaceXS)
                if hasMatches {
                    Badge(text: "\(item.matchCount)", tone: .accent)
                }
            }
            // Each level steps in by one gutter, on the leading side so right-to-left mirrors it.
            .padding(.leading, CGFloat(item.level - 1) * DocsSpacing.spaceBase)
            .padding(.horizontal, DocsSpacing.gutter)
            .frame(maxWidth: .infinity, minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        // The indent and size that show the level, for the ear and the Headings rotor.
        .accessibilityAddTraits(.isHeader)
        .accessibilityHeading(item.level == 1 ? .h1 : item.level == 2 ? .h2 : .h3)
        .accessibilityValue(hasMatches ? loc.format(.outline_section_matches_a11y, item.matchCount) : "")
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: DocsFont.headline
        case 2: DocsFont.body
        default: DocsFont.subhead
        }
    }

    private func headingColor(level: Int, hasMatches: Bool) -> Color {
        if hasMatches { return theme.colors.textBrand }
        return level >= 3 ? theme.colors.textSecondary : theme.colors.textPrimary
    }
}

/// The Command-F entry point: a zero-size button whose only job is to own the key equivalent.
///
/// The editor has no menu bar command to hang a shortcut on, so a hidden control carries it. The
/// label is real text because iPadOS lists the shortcut by it in the Command-key overlay.
struct DocumentFindShortcut: View {
    let title: String
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!isEnabled)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

/// Presents the outline sheet and owns the Command-F shortcut that opens it, as one modifier so the
/// editor's already long modifier chain gains a single line rather than two.
struct DocumentOutlinePresentation: ViewModifier {
    @Binding var isPresented: Bool
    let focusesFind: Bool
    let documentTitle: String
    let blocks: [EditorBlock]
    let findShortcutTitle: String
    let findShortcutEnabled: Bool
    /// Set when another presentation was asked for while the sheet is up: the sheet then closes so
    /// that one can present once it is gone (see `OutlinePresentationGate`).
    let closesOutline: Bool
    let onFindShortcut: () -> Void
    let onScroll: (EditorScrollTarget) -> Void
    /// Runs as the sheet appears.
    let onAppear: () -> Void
    /// Runs after the sheet has finished dismissing — where a presentation requested while the
    /// outline was up (see `OutlinePresentationGate`) can safely come up.
    let onDismiss: () -> Void
    let onSelectHeading: (UUID) -> Void
    var onQueryMatch: ((EditorScrollTarget) -> Void)? = nil
    /// Tints the match find stepped to, or clears the tint (B4).
    var onHighlight: ((FindMatch?) -> Void)? = nil
    /// An editor under a pushed one, or in a tab not selected, stays alive: the menu bar's Find
    /// must reach only the one on screen.
    @State private var isOnScreen = false

    func body(content: Content) -> some View {
        content
            .background {
                // On the Mac the Edit menu's Find in this document carries Command-F instead.
                #if !targetEnvironment(macCatalyst)
                    DocumentFindShortcut(
                        title: findShortcutTitle, isEnabled: findShortcutEnabled, action: onFindShortcut)
                #endif
            }
            .onAppear { isOnScreen = true }
            .onDisappear { isOnScreen = false }
            .focusedSceneValue(\.findInDocument, isOnScreen && findShortcutEnabled ? onFindShortcut : nil)
            .modifier(
                OutlinePresentation(
                    isPresented: $isPresented, focusesFind: focusesFind, documentTitle: documentTitle,
                    blocks: blocks, onScroll: onScroll, onSelectHeading: onSelectHeading,
                    onQueryMatch: onQueryMatch, onHighlight: onHighlight, onAppear: onAppear,
                    onDismiss: onDismiss)
            )
            .onChange(of: closesOutline) { _, closes in
                if closes { isPresented = false }
            }
    }
}

/// Presents the outline as a sheet on iPhone and iPad and as a toolbar popover on the Mac.
private struct OutlinePresentation: ViewModifier {
    @Binding var isPresented: Bool
    let focusesFind: Bool
    let documentTitle: String
    let blocks: [EditorBlock]
    let onScroll: (EditorScrollTarget) -> Void
    let onSelectHeading: ((UUID) -> Void)?
    let onQueryMatch: ((EditorScrollTarget) -> Void)?
    let onHighlight: ((FindMatch?) -> Void)?
    let onAppear: () -> Void
    let onDismiss: () -> Void
    @Environment(LocalizationStore.self) private var loc

    func body(content: Content) -> some View {
        if DocumentOutlineLayout.usesPopover(
            isMac: DocsPlatform.isMac, isPad: UIDevice.current.userInterfaceIdiom == .pad)
        {
            content.popover(
                isPresented: $isPresented, attachmentAnchor: .point(.topTrailing), arrowEdge: .top
            ) {
                outline
                    .environment(loc)
                    .frame(
                        minWidth: DocumentOutlineLayout.popoverWidth, idealWidth: DocumentOutlineLayout.popoverWidth,
                        maxWidth: DocsPlatform.isMac ? DocumentOutlineLayout.popoverWidth : .infinity,
                        minHeight: DocsPlatform.isMac ? DocumentOutlineLayout.popoverHeight : nil,
                        idealHeight: DocumentOutlineLayout.popoverHeight,
                        maxHeight: DocsPlatform.isMac ? DocumentOutlineLayout.popoverHeight : .infinity
                    )
                    .presentationDetents([.medium, .large])
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationDragIndicator(.visible)
                    .onAppear(perform: onAppear)
                    // Release held presentations on the next turn, once UIKit has finished removing the popover.
                    .onDisappear { DispatchQueue.main.async(execute: onDismiss) }
            }
        } else {
            content.sheet(isPresented: $isPresented, onDismiss: onDismiss) {
                outline
                    .environment(loc)
                    .presentationDetents([.medium, .large])
                    // Let the canvas behind the half-height sheet be seen and scrolled while stepping
                    // through matches.
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationDragIndicator(.visible)
                    .onAppear(perform: onAppear)
            }
        }
    }

    private var outline: some View {
        DocumentOutlineSheet(
            documentTitle: documentTitle, blocks: blocks, focusesFind: focusesFind, onScroll: onScroll,
            onSelectHeading: onSelectHeading, onQueryMatch: onQueryMatch, onHighlight: onHighlight)
    }
}
