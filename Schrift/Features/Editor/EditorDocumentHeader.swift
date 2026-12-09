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
    /// The tap-to-append space below the last block.
    case trailer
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
struct EditorDocumentHeader<Status: View>: View {
    @Environment(\.docsTheme) private var theme
    let title: String
    /// Non-nil draws the title as an editable field. Same font, tracking and
    /// colour either way — only the caret differs.
    let onEditTitle: ((String) -> Void)?
    let reach: LinkReach
    let peers: [CollaborationPeer]
    var onConsumeInitialTitleFocus: (() -> Bool)? = nil
    var onTitleFocusChange: ((Bool) -> Void)? = nil
    @ViewBuilder var status: () -> Status

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isTitleFocused: Bool
    @State private var titleSelection: TextSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: EditorBlockMetrics.titleToMetadataSpacing) {
            titleView
                .font(DocsDocumentFont.font(DocsTypographySpec.title1))
                .docsTracking(DocsTypographySpec.title1, DocsTracking.tight)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: DocsSpacing.spaceXS) {
                LinkReachPill(reach: reach)
                status()
                Spacer(minLength: DocsSpacing.spaceXS)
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
            // caption against a `SaveStatusIndicator` that floors itself at
            // `rowMinHeight` — so swapping one for the other moves nothing below.
            //
            // It does **not** give anything in the row a tap target: a `Button`
            // hit-tests the shape its label draws, so a row floored at 44pt
            // around a one-line `Text` is still a one-line target. Each
            // interactive thing in this slot floors its own label
            // (`SaveStatusIndicator` does; `syncCaptionLabel`'s retry does).
            .frame(minHeight: DocsSpacing.rowMinHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var titleView: some View {
        if let onEditTitle {
            // The placeholder doubles as the field's accessibility label, which
            // is why this needs none of its own.
            TextField(
                loc[.common_untitled], text: Binding(get: { title }, set: { @MainActor in onEditTitle($0) }),
                selection: $titleSelection, axis: .vertical
            )
            .accessibilityIdentifier("editor.header.title")
            .foregroundStyle(theme.colors.textPrimary)
            .focused($isTitleFocused)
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
                titleSelection = TextSelection(range: title.startIndex..<title.endIndex)
                isTitleFocused = true
            }
        } else {
            // The same placeholder the field shows, rather than the empty string
            // the reading surface used to render: an untitled document otherwise
            // has a title line while editing and none while reading, so the body
            // moves by a whole title's height on the swap.
            Text(title.isEmpty ? loc[.common_untitled] : title)
                .accessibilityIdentifier("editor.header.title")
                .foregroundStyle(title.isEmpty ? theme.colors.textTertiary : theme.colors.textPrimary)
                .accessibilityAddTraits(.isHeader)
        }
    }
}
