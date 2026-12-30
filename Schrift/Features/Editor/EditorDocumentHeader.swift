import SwiftUI

/// A canvas target for caret visibility and filtered/full reading/editing handoff.
///
/// An enum rather than a bare `UUID?` so the header and the trailing tap target
/// are expressible without minting sentinel ids that could be mistaken for a
/// block's.
enum EditorScrollTarget: Hashable {
    case header
    /// Reading uses model block IDs; editing resolves them to native input row IDs.
    case block(UUID)
    /// A find match: scrolls to the match's line inside its block when the block is long.
    case match(FindMatch)
    /// The tap-to-append space below the last block.
    case trailer
}

/// The document header's measurements, per platform.
///
/// The Mac opens a page with editorial air and a quiet byline; the phone keeps
/// the touch-sized row it had. Every value is a function of the platform so the
/// iOS test run can pin the Mac numbers without a Mac build.
enum EditorDocumentHeaderMetrics {
    /// The page icon drawn above the title on the Mac.
    static let pageIconSize: CGFloat = 48

    /// Page icon → title, inside the header.
    static let pageIconToTitleSpacing = DocsSpacing.spaceSM

    /// Title → metadata row, inside the header.
    static let titleToMetadataSpacing = DocsSpacing.spaceXS

    /// The space above the header, under the title bar.
    static func topPadding(mac: Bool) -> CGFloat {
        mac ? DocsSpacing.space2XL : DocsSpacing.spaceSM
    }

    /// The metadata row's floor. The Mac's quiet line is a control-height row;
    /// the phone keeps the touch floor.
    static func metadataRowMinHeight(mac: Bool) -> CGFloat {
        mac ? DocsSpacing.controlHeight(mac: true) : DocsSpacing.rowMinHeight
    }

    /// Document header → first block.
    static func headerToBodySpacing(mac: Bool) -> CGFloat {
        mac ? DocsSpacing.spaceLG : DocsSpacing.spaceMD
    }

    /// Whether the leading emoji is drawn as a page icon above the title rather
    /// than inline before it.
    static func drawsPageIconAboveTitle(mac: Bool) -> Bool { mac }

    /// The title as it is now, split around its page icon. Nil while no icon is drawn: the field
    /// then holds the whole title, an emoji typed since the last drawing included.
    static func splitTitle(drawn: String, current: String, mac: Bool) -> EditorHeaderTitle? {
        guard drawsPageIconAboveTitle(mac: mac), EditorHeaderTitle(drawn).emoji != nil else { return nil }
        return EditorHeaderTitle(current)
    }
}

/// A title split for the Mac header: the leading emoji (drawn as the page
/// icon), the whitespace after it, and the text the title field edits.
///
/// Unlike `docTitleParts`, an emoji-only title still yields its emoji (the icon
/// stays, the field is empty) and trailing whitespace is kept — the field is
/// live, and trimming it would eat the space between two words as it is typed.
struct EditorHeaderTitle: Equatable {
    var emoji: String?
    var separator: String
    var field: String

    init(_ title: String) {
        guard let first = title.first, docTitleCharacterIsEmoji(first) else {
            self.emoji = nil
            self.separator = ""
            self.field = title
            return
        }
        let rest = title.dropFirst()
        let field = rest.drop(while: { $0.isWhitespace })
        self.emoji = String(first)
        self.separator = String(rest[rest.startIndex..<field.startIndex])
        self.field = String(field)
    }

    /// The title to save after the field changed to `fieldText`. The original
    /// separator is kept, so editing never rewrites "🚀Foo" as "🚀 Foo"; text
    /// typed after an emoji-only title gets a single space.
    func stored(fieldText: String) -> String {
        guard let emoji else { return fieldText }
        if fieldText.isEmpty { return emoji }
        return emoji + (field.isEmpty && separator.isEmpty ? " " : separator) + fieldText
    }
}

/// The document's title and its metadata row — one view, drawn by **both**
/// editor surfaces.
///
/// Reading and editing used to have entirely different headers: a `Text` title
/// with tight tracking over a reach/sync/presence row, versus a bare `TextField`
/// with no tracking and no row at all, plus a save-status strip pinned *above*
/// the canvas. The first block therefore moved ~38pt up on tap, and moved back
/// down ~52pt again on the first keystroke when that strip materialised. Sharing
/// the header makes both of those unrepresentable.
///
/// The `status` slot is what each surface still gets to choose: the reading
/// surface puts its sync caption there, the editing surface its
/// `SaveStatusIndicator`. Both are floored to the same row height, so swapping
/// one for the other cannot move anything below.
///
/// On the Mac the header opens with `space2XL` of air, draws a leading emoji as
/// a page icon above the title, and states reach and sync as one quiet
/// `footnote` line — the reach part a button that opens Share. The phone keeps
/// the inline emoji and the `LinkReachPill` row.
struct EditorDocumentHeader<Status: View>: View {
    @Environment(\.docsTheme) private var theme
    let title: String
    /// Non-nil draws the title as an editable field. Same font, tracking and
    /// colour either way — only the caret differs.
    let onEditTitle: ((String) -> Void)?
    /// The title as it is now, for the field. `title` is as old as the last drawing, and several keys
    /// can come between two drawings: a field compared with it, or put back to it, loses them.
    var currentTitle: (() -> String)? = nil
    let reach: LinkReach
    let peers: [CollaborationPeer]
    /// Opens the Share sheet from the Mac's reach control. Nil draws the reach
    /// as a plain label (and is what the phone always does).
    var onOpenShare: (() -> Void)? = nil
    var onConsumeInitialTitleFocus: (() -> Bool)? = nil
    var onTitleFocusChange: ((Bool) -> Void)? = nil
    /// Return in the title field: a title has no second line, so the caret goes to the body. False
    /// when the body cannot take it.
    var onTitleReturn: (() -> Bool)? = nil
    @ViewBuilder var status: () -> Status

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var isTitleFocused: Bool
    @State private var titleSelection: TextSelection?
    @ScaledMetric(relativeTo: .largeTitle) private var pageIconSize = EditorDocumentHeaderMetrics.pageIconSize

    private var isMac: Bool { DocsPlatform.isMac }

    /// The title split around its page icon; nil where the emoji stays inline.
    private var splitTitle: EditorHeaderTitle? {
        EditorDocumentHeaderMetrics.splitTitle(drawn: title, current: currentTitle?() ?? title, mac: isMac)
    }

    /// The leading emoji, when the Mac draws it as the page icon.
    private var pageIconEmoji: String? { splitTitle?.emoji }

    /// What the title line shows: the title without the emoji the page icon
    /// already carries.
    private var displayedTitle: String { splitTitle?.field ?? currentTitle?() ?? title }

    var body: some View {
        VStack(alignment: .leading, spacing: EditorDocumentHeaderMetrics.titleToMetadataSpacing) {
            VStack(alignment: .leading, spacing: EditorDocumentHeaderMetrics.pageIconToTitleSpacing) {
                if let pageIconEmoji {
                    Text(pageIconEmoji)
                        .font(.system(size: pageIconSize))
                        .accessibilityHidden(true)
                }
                titleView
                    .documentFont(DocsTypographySpec.title1)
                    .docsTracking(DocsTypographySpec.title1, DocsTracking.tight)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            metadataRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metadataRow: some View {
        // Side by side, the pill and the status break words at accessibility sizes.
        let isStacked = rowUsesStackedLayout(dynamicTypeSize)
        let layout =
            isStacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DocsSpacing.spaceXS))
            : AnyLayout(HStackLayout(spacing: DocsSpacing.spaceXS))
        return layout {
            if isMac {
                reachControl
                if !isStacked {
                    Text("·")
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.textSecondary)
                        .accessibilityHidden(true)
                }
            } else {
                LinkReachPill(reach: reach)
            }
            // Stacked, the row's own floor no longer covers the status, so swapping it would move the body.
            status()
                .frame(minHeight: isStacked ? EditorDocumentHeaderMetrics.metadataRowMinHeight(mac: isMac) : nil)
            if !isStacked {
                Spacer(minLength: DocsSpacing.spaceXS)
            }
            PresenceBar(peers: peers, size: 22, max: 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // A collaborator arriving springs in (a fade under Reduce Motion). The animation is
        // attached here, to the row that is always present, because `PresenceBar` itself
        // renders nothing while alone — an animation on a view that does not exist yet
        // cannot run for the first peer.
        .animation(
            DocsMotion.presenceArrivalAnimation(reduceMotion: reduceMotion), value: peers.map(\.clientID)
        )
        // A floor, never a fixed height (which would clip at larger text
        // sizes). It equalises the two surfaces' status slots — a footnote
        // caption against a `SaveStatusIndicator` that floors itself at the
        // same height — so swapping one for the other moves nothing below.
        //
        // It does **not** give anything in the row a tap target: a `Button`
        // hit-tests the shape its label draws, so a row floored around a
        // one-line `Text` is still a one-line target. Each
        // interactive thing in this slot floors its own label
        // (`SaveStatusIndicator` does; `syncCaptionLabel`'s retry does).
        .frame(minHeight: EditorDocumentHeaderMetrics.metadataRowMinHeight(mac: isMac))
    }

    /// The Mac's reach: a quiet glyph and label, a button when Share is
    /// available. No capsule — the least important fact on the page should not
    /// be its heaviest element.
    @ViewBuilder private var reachControl: some View {
        let style = LinkReachPillStyleResolver.style(reach: reach, theme: theme)
        let label = HStack(spacing: DocsSpacing.space3xs) {
            MaterialSymbol(style.icon, size: 14)
            Text(loc[style.labelKey])
                .font(DocsFont.footnote)
        }
        .foregroundStyle(theme.colors.textSecondary)
        .frame(minHeight: DocsSpacing.controlHeight(mac: true))
        .contentShape(Rectangle())

        if let onOpenShare {
            Button(action: onOpenShare) { label }
                .buttonStyle(.plain)
                .accessibilityLabel(loc[style.labelKey])
                .accessibilityHint(loc[style.hintKey])
        } else {
            label
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(loc[style.labelKey])
        }
    }

    @ViewBuilder private var titleView: some View {
        if let onEditTitle {
            TextField(
                loc[.common_untitled],
                text: Binding(
                    get: { displayedTitle },
                    set: { @MainActor in
                        guard let text = titleFieldText(typed: $0, over: displayedTitle) else {
                            // The body taking the caret ends the title's focus. Ending it here as well
                            // can land late, in the middle of quick typing, and drop the body's caret.
                            if onTitleReturn?() != true { isTitleFocused = false }
                            return
                        }
                        onEditTitle(splitTitle?.stored(fieldText: text) ?? text)
                    }),
                selection: $titleSelection, axis: .vertical
            )
            // Otherwise the placeholder names the field, and a titled page's is "Untitled document".
            .accessibilityLabel(loc[.editor_title_field_a11y])
            .accessibilityIdentifier("editor.header.title")
            .foregroundStyle(theme.colors.textPrimary)
            .focused($isTitleFocused)
            // Delete in an empty field removes the page icon, the only way to edit it.
            .onKeyPress(.delete) {
                guard pageIconEmoji != nil, displayedTitle.isEmpty else { return .ignored }
                onEditTitle("")
                return .handled
            }
            // The field's text changes shape when the icon appears or goes; a
            // selection into the old string would be stale.
            .onChange(of: pageIconEmoji) { _, _ in titleSelection = nil }
            .onChange(of: isTitleFocused) { _, focused in
                onTitleFocusChange?(focused)
            }
            .onDisappear {
                onTitleFocusChange?(false)
            }
            .task {
                guard onConsumeInitialTitleFocus?() == true else { return }
                // Select the creation title without clearing it or marking a draft dirty.
                // The next keystroke replaces it; ordinary/manual edits retain their caret.
                titleSelection = TextSelection(range: displayedTitle.startIndex..<displayedTitle.endIndex)
                isTitleFocused = true
            }
        } else {
            // The same placeholder the field shows, rather than the empty string
            // the reading surface used to render: an untitled document otherwise
            // has a title line while editing and none while reading, so the body
            // moves by a whole title's height on the swap.
            Text(displayedTitle.isEmpty ? loc[.common_untitled] : displayedTitle)
                .accessibilityIdentifier("editor.header.title")
                .foregroundStyle(displayedTitle.isEmpty ? theme.colors.textTertiary : theme.colors.textPrimary)
                // The whole title, page icon emoji included: the icon itself is hidden from VoiceOver.
                .accessibilityLabel(title.isEmpty ? loc[.common_untitled] : title)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

/// What the title field holds after an edit, or nil when the edit was Return, which leaves the title
/// as it was (even with all of it selected). Pasted line breaks become spaces.
func titleFieldText(typed: String, over current: String) -> String? {
    // A title written elsewhere can hold line breaks already; only a new one is a Return or a paste.
    guard typed.count(where: \.isNewline) > current.count(where: \.isNewline) else { return typed }
    let isReturn = typed.indices.contains { index in
        let (before, after) = (typed[..<index], typed[typed.index(after: index)...])
        return typed[index].isNewline && typed.count <= current.count + 1
            && current.hasPrefix(before) && current.hasSuffix(after)
    }
    return isReturn
        ? nil : typed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: " ")
}

#Preview {
    VStack(alignment: .leading, spacing: DocsSpacing.spaceLG) {
        EditorDocumentHeader(
            title: "🚀 Release checklist", onEditTitle: nil, reach: .restricted, peers: []
        ) {
            Text("Synced 1m ago")
                .font(DocsFont.footnote)
                .foregroundStyle(DocsColor.textSecondary)
        }
        EditorDocumentHeader(
            title: "Public notes", onEditTitle: nil, reach: .public, peers: []
        ) {
            Text("Saving…")
                .font(DocsFont.footnote)
                .foregroundStyle(DocsColor.textSecondary)
        }
    }
    .padding()
    .environment(LocalizationStore())
}
