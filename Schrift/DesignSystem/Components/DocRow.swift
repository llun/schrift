import SwiftUI

func docRowReachIndicatorIcon(reach: LinkReach) -> MaterialIcon? {
    switch reach {
    case .restricted: return nil
    case .authenticated: return .vpn_lock
    case .public: return .public
    }
}

/// Pure and testable: the *localized* label strings are resolved by the caller
/// (from `LocalizationStore`) and passed in, so this only owns the branching/
/// ordering logic, not the translation lookup.
func docRowAccessibilityLabel(
    title: String,
    excerpt: String = "",
    reach: LinkReach,
    date: String,
    pageCountLabel: String = "",
    pinned: Bool,
    pendingSync: Bool = false,
    pendingSyncLabel: String = "",
    pendingDelete: Bool = false,
    pendingDeleteLabel: String = "",
    availableOfflineLabel: String = "",
    pinnedLabel: String,
    sharedWithOrganizationLabel: String,
    publicLabel: String
) -> String {
    var parts = [title]
    if pinned {
        parts.append(pinnedLabel)
    }
    // The badge itself is `accessibilityHidden` — the row ignores its children and composes
    // one label — so a state whose *only* visual signal is that glyph has to be spoken here
    // or it is invisible to VoiceOver.
    // Ahead of `pendingSync` for the same reason its glyph is: a document waiting to be
    // deleted is the more actionable fact, and the two can never both be true anyway
    // (tombstones name server ids, `pendingSync` rows client-minted ones).
    if pendingDelete, !pendingDeleteLabel.isEmpty {
        parts.append(pendingDeleteLabel)
    } else if pendingSync, !pendingSyncLabel.isEmpty {
        parts.append(pendingSyncLabel)
    } else if !availableOfflineLabel.isEmpty {
        parts.append(availableOfflineLabel)
    }
    switch reach {
    case .restricted:
        break
    case .authenticated:
        parts.append(sharedWithOrganizationLabel)
    case .public:
        parts.append(publicLabel)
    }
    if !date.isEmpty {
        parts.append(date)
    }
    if !pageCountLabel.isEmpty {
        parts.append(pageCountLabel)
    }
    // The excerpt is the document's own text and the least predictable part of the label, so it
    // is spoken last, after the state and metadata that tell a listener what the row is.
    if !excerpt.isEmpty {
        parts.append(docRowSpokenExcerpt(excerpt))
    }
    return parts.joined(separator: ", ")
}

/// "4 pages" for a document with sub-pages, `nil` when it has none. Plural-aware through
/// `LocalizationStore.plural` (Slovene dual/few included).
@MainActor
func docRowPageCountLabel(_ count: Int, loc: LocalizationStore) -> String? {
    guard count > 0 else { return nil }
    return loc.plural(
        count, one: .docrow_pages_one, other: .docrow_pages_other,
        two: .docrow_pages_two, few: .docrow_pages_few)
}

/// The line under a sidebar row's title: what there is of the date and the page count.
func docRowSidebarDetail(date: String, pageCountLabel: String?) -> String {
    [date, pageCountLabel ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
}

/// Whether a document row stacks its title above its metadata instead of sharing
/// one line with it.
///
/// The trailing date holds `layoutPriority(1)` so it is never the thing that
/// truncates — which is right until the text is large enough that the title has
/// no room left and collapses to "A…". At accessibility sizes the two get their
/// own lines instead, per the HIG's guidance to reflow rather than truncate.
func rowUsesStackedLayout(_ dynamicTypeSize: DynamicTypeSize) -> Bool {
    dynamicTypeSize.isAccessibilitySize
}

/// How many characters of leading context an excerpt keeps before the first search match
/// (`searchExcerptWindow`), per line shown. A match starting later than that is windowed, so it
/// sits near the start of the line whatever the Dynamic Type size or script width.
let docRowExcerptLeadingCharacters = 12

/// The query a row highlights, or nil for plain text. Rows queued for deletion are drawn dimmed
/// and struck through as a whole, so they never carry match highlights.
func docRowHighlightQuery(_ query: String?, pendingDelete: Bool) -> String? {
    guard !pendingDelete, let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
        return nil
    }
    return query
}

/// The Mac sidebar's compact document row: one 32pt line, no page pill, no pin badge, no second
/// line. iPhone and iPad keep `DocRow`'s ledger row, and so does the Mac's page canvas.
enum MacSidebarRowLayout {
    static let height: CGFloat = 32
    static let iconSize: CGFloat = 20
}

struct MacSidebarRowMetrics: Equatable {
    let isCompact: Bool
    let height: CGFloat
    let showsPageCountPill: Bool
    let showsPinBadge: Bool
    let showsSecondLine: Bool
}

func macSidebarRowMetrics(mac: Bool, sidebar: Bool) -> MacSidebarRowMetrics {
    let compact = mac && sidebar
    return MacSidebarRowMetrics(
        isCompact: compact,
        height: compact ? MacSidebarRowLayout.height : DocsSpacing.rowMinHeight,
        showsPageCountPill: !compact,
        showsPinBadge: !compact,
        showsSecondLine: !compact)
}

/// Whether this canvas draws the Mac sidebar's compact document rows.
func macSidebarRowsAreCompact(canvasRole: DocsCanvasRole, mac: Bool = DocsPlatform.isMac) -> Bool {
    macSidebarRowMetrics(mac: mac, sidebar: canvasRole == .sidebar).isCompact
}

struct DocRow: View {
    @Environment(\.docsTheme) private var theme
    var emoji: String? = nil
    var title: String = "Untitled document"
    var pinned: Bool = false
    var reach: LinkReach = .restricted
    var date: String = ""
    var offlineAvailable: Bool = false
    /// Created on this device and not yet on the server. Distinct from `offlineAvailable`,
    /// which means the opposite direction of travel: a *server* document that opens from
    /// this device while there is no connection. Both can be true at once, so the `if/else if` ordering below is load-bearing, not defensive:
    /// this is the more actionable of the two, because it is *why* the document is missing
    /// from the web.
    var pendingSync: Bool = false
    /// Deleted on this device, waiting for the server to be told. The row stays visible and
    /// struck through rather than vanishing, because the deletion is still undoable — tapping
    /// it offers exactly that instead of opening the document.
    ///
    /// Mutually exclusive with `pendingSync` in practice: a tombstone names a **server** id,
    /// a `pendingSync` row a client-minted one. The ordering below states the precedence
    /// anyway rather than relying on that.
    var pendingDelete: Bool = false
    /// A line of the document's text under the title. Blank or whitespace-only is treated as absent.
    var excerpt: String? = nil
    /// The document's sub-page count (`Document.numchild`); a badge shows when it is above zero.
    var pageCount: Int = 0
    /// Seeds the tile's soft tint (the document id); nil keeps the single brand tint.
    var tintSeed: UUID? = nil
    /// Search results pass the query so the matched words in the title and excerpt are drawn
    /// highlighted, and an excerpt whose match is out of sight starts near it. nil (every other
    /// list) draws plain text. The VoiceOver label never carries the highlight.
    var highlightQuery: String? = nil
    /// The document open beside the list (the iPad and Mac sidebar): a fill marks the row — the
    /// sidebar's own selection token there, `brandFillSubtle` on a page canvas.
    var selected: Bool = false
    var onOpen: (() -> Void)? = nil

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.docsCanvasRole) private var canvasRole

    private var isStacked: Bool { rowUsesStackedLayout(dynamicTypeSize) }
    private var excerptText: String? { docRowExcerptText(excerpt) }
    private var activeHighlightQuery: String? {
        docRowHighlightQuery(highlightQuery, pendingDelete: pendingDelete)
    }
    private var pageCountText: String? { docRowPageCountLabel(pageCount, loc: loc) }
    /// The stacked row's line of icons and date holds something.
    private var hasStateLine: Bool {
        docRowReachIndicatorIcon(reach: reach) != nil || pendingDelete || pendingSync || offlineAvailable
            || !date.isEmpty
    }
    /// A second line exists (excerpt and/or page count), so the title may wrap to two lines.
    private var hasDetailLine: Bool { excerptText != nil || pageCountText != nil }
    /// The sidebar draws the open document on its own `surfaceSunken`, where `brandFillSubtle` is
    /// that same colour on Mist and Paper — so there it takes the sidebar's selection token, and a
    /// page canvas keeps the brand subtle fill.
    private var selectedFill: Color {
        guard selected else { return .clear }
        return canvasRole == .sidebar ? theme.colors.sidebarSelection : theme.colors.brandFillSubtle
    }

    var body: some View {
        HStack(alignment: isStacked ? .top : .center, spacing: DocsSpacing.spaceSM) {
            DocIcon(emoji: emoji, tinted: true, pinned: pinned, tintSeed: tintSeed)

            if isStacked {
                VStack(alignment: .leading, spacing: DocsSpacing.space3xs) {
                    titleLine
                    if let excerptText, !isPadSidebar || activeHighlightQuery != nil {
                        excerptLabel(excerptText, lines: 2)
                    }
                    if hasStateLine {
                        HStack(spacing: DocsSpacing.space2xs) {
                            reachIndicator
                            offlineIndicator
                            dateLabel
                        }
                    }
                    pageCountBadge
                }
                Spacer(minLength: 0)
            } else if isPadSidebar {
                // The iPad sidebar is narrow: the title has the full width, and the date and page
                // count share the line under it. The document's text shows only as a search match.
                VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                    titleLine
                    if let excerptText, activeHighlightQuery != nil {
                        excerptLabel(excerptText, lines: 1)
                    }
                    if hasStateLine || pageCountText != nil {
                        HStack(spacing: DocsSpacing.space2xs) {
                            reachIndicator
                            offlineIndicator
                            sidebarDetailLabel
                        }
                    }
                }
                Spacer(minLength: 0)
            } else if hasDetailLine {
                // Ledger shape: the date stays trailing on the title's first line; the
                // excerpt fills the second line with the page badge trailing it.
                VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                    HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                        titleLine
                        Spacer(minLength: DocsSpacing.spaceXS)
                        offlineIndicator
                        dateLabel
                    }
                    HStack(spacing: DocsSpacing.spaceXS) {
                        if let excerptText {
                            excerptLabel(excerptText, lines: 1)
                        }
                        Spacer(minLength: 0)
                        pageCountBadge
                    }
                }
            } else {
                titleLine
                Spacer(minLength: DocsSpacing.spaceXS)
                offlineIndicator
                dateLabel
            }
        }
        .padding(.horizontal, DocsSpacing.spaceSM)
        .padding(.vertical, DocsSpacing.spaceSM - DocsSpacing.space4xs)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .background(
            selectedFill,
            in: RoundedRectangle(cornerRadius: DocsRadius.md, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture { onOpen?() }
        // Collapse the row into a single button carrying the composed label,
        // otherwise the child Texts/glyphs stay separately focusable and the
        // label is never applied.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            docRowAccessibilityLabel(
                title: title, excerpt: excerptText ?? "", reach: reach, date: date,
                pageCountLabel: pageCountText ?? "", pinned: pinned,
                pendingSync: pendingSync, pendingSyncLabel: loc[.docrow_on_this_device],
                pendingDelete: pendingDelete, pendingDeleteLabel: loc[.docrow_pending_delete],
                availableOfflineLabel: offlineAvailable ? loc[.docrow_available_offline] : "",
                pinnedLabel: loc[.docrow_pinned],
                sharedWithOrganizationLabel: loc[.docrow_shared_with_organization],
                publicLabel: loc[.docrow_public]
            )
        )
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        // The label above is a sentence; Voice Control needs the row's name to open it by.
        .accessibilityInputLabels([title])
        // `.ignore` drops the tap: Switch Control and a row whose middle is covered need the action.
        .accessibilityAction { onOpen?() }
    }

    /// Title and its inline reach glyph sit 6pt apart (reference), while the
    /// DocIcon keeps the outer 12pt gap.
    private var titleLine: some View {
        HStack(spacing: DocsSpacing.space2xs) {
            highlightedText(title, font: DocsFont.body)
                .font(DocsFont.body)
                .foregroundStyle(pendingDelete ? theme.colors.textTertiary : theme.colors.textPrimary)
                .strikethrough(pendingDelete)
                .lineLimit(
                    docRowTitleLineLimit(
                        hasDetailLine: hasDetailLine, isStacked: isStacked, inSidebar: canvasRole == .sidebar)
                )
                .fixedSize(horizontal: false, vertical: true)

            if !isStacked, !isPadSidebar {
                reachIndicator
            }
        }
    }

    @ViewBuilder
    private var reachIndicator: some View {
        if let indicatorIcon = docRowReachIndicatorIcon(reach: reach) {
            MaterialSymbol(indicatorIcon, size: 16)
                .foregroundStyle(theme.colors.textTertiary)
        }
    }

    /// Plain `Text` unless a search query is set, in which case the matched words are highlighted
    /// with a soft accent tint and a semibold weight.
    private func highlightedText(_ string: String, font: Font) -> Text {
        guard let query = activeHighlightQuery else { return Text(string) }
        return Text(
            searchHighlightedString(
                string, query: query, locale: loc.locale, font: font,
                background: theme.colors.accentTint, foreground: theme.colors.textPrimary))
    }

    private func excerptLabel(_ text: String, lines: Int) -> some View {
        let shown =
            activeHighlightQuery.map {
                searchExcerptWindow(
                    text, query: $0, locale: loc.locale, leadingContext: docRowExcerptLeadingCharacters * lines)
            } ?? text
        return highlightedText(shown, font: DocsFont.footnote)
            .font(DocsFont.footnote)
            .foregroundStyle(theme.colors.textSecondary)
            .lineLimit(lines)
            .truncationMode(.tail)
    }

    @ViewBuilder
    private var pageCountBadge: some View {
        if let pageCountText {
            Text(pageCountText)
                .font(DocsFont.caption)
                .foregroundStyle(theme.colors.textSecondary)
                .lineLimit(1)
                .padding(.horizontal, DocsSpacing.spaceXS)
                .padding(.vertical, DocsSpacing.space4xs)
                .background(theme.colors.surfaceMuted, in: Capsule())
                .layoutPriority(1)
        }
    }

    @ViewBuilder
    private var offlineIndicator: some View {
        if pendingDelete {
            MaterialSymbol(.delete, size: 16)
                .foregroundStyle(theme.colors.gray350)
                .accessibilityLabel(loc[.docrow_pending_delete])
        } else if pendingSync {
            MaterialSymbol(.cloud_off, size: 16)
                .foregroundStyle(theme.colors.gray350)
                .accessibilityLabel(loc[.docrow_on_this_device])
        } else if offlineAvailable {
            MaterialSymbol(.cloud_done, size: 16)
                .foregroundStyle(theme.colors.gray350)
                .accessibilityLabel(loc[.docrow_available_offline])
        }
    }

    private var isPadSidebar: Bool {
        canvasRole == .sidebar && !macSidebarRowsAreCompact(canvasRole: canvasRole)
    }

    /// "3d ago · 4 pages".
    @ViewBuilder
    private var sidebarDetailLabel: some View {
        let detail = docRowSidebarDetail(date: date, pageCountLabel: pageCountText)
        if !detail.isEmpty {
            Text(detail)
                .font(DocsFont.footnote)
                .foregroundStyle(selected ? theme.colors.sidebarSelectionDateInk : theme.colors.textTertiary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var dateLabel: some View {
        if !date.isEmpty {
            Text(date)
                .font(DocsFont.footnote)
                .foregroundStyle(selected ? theme.colors.sidebarSelectionDateInk : theme.colors.textTertiary)
                .lineLimit(1)
                .layoutPriority(isStacked ? 0 : 1)
        }
    }
}

/// The Mac sidebar's row container: the disclosure slot and the row share one 32pt highlight,
/// so the selection covers the chevron. Off the Mac sidebar it is a plain `HStack`, leaving the
/// iPhone and iPad rows exactly as they were.
struct MacSidebarRow<Content: View>: View {
    @Environment(\.docsTheme) private var theme
    var selected: Bool = false
    var compact: Bool = true
    var indent: CGFloat = 0
    @ViewBuilder var content: () -> Content

    @State private var isHovered = false

    var body: some View {
        if compact {
            HStack(spacing: 0) { content() }
                .padding(.leading, indent)
                .frame(height: MacSidebarRowLayout.height)
                .background(fill, in: RoundedRectangle(cornerRadius: DocsRadius.md, style: .continuous))
                .contentShape(Rectangle())
                .macHover($isHovered)
        } else {
            HStack(spacing: 0) { content() }
        }
    }

    private var fill: Color {
        if selected { return theme.colors.sidebarSelection }
        return isHovered ? theme.colors.surfaceMuted : .clear
    }
}

/// The Mac sidebar's document row: one 32pt line — a small icon, the title and the date. The
/// page count and the second line are gone; the count stays in the VoiceOver label. The pin
/// badge is never drawn here, because the Pinned section already says it.
struct MacSidebarDocRow: View {
    @Environment(\.docsTheme) private var theme
    var emoji: String? = nil
    var title: String = ""
    var reach: LinkReach = .restricted
    var date: String = ""
    var offlineAvailable: Bool = false
    var pendingSync: Bool = false
    var pendingDelete: Bool = false
    var tintSeed: UUID? = nil
    var selected: Bool = false
    var accessibilityLabel: String = ""
    var onOpen: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: DocsSpacing.spaceXS) {
            DocIcon(emoji: emoji, size: MacSidebarRowLayout.iconSize, tinted: false, tintSeed: tintSeed)
            Text(title)
                .font(DocsFont.body.weight(selected ? .medium : .regular))
                .foregroundStyle(pendingDelete ? theme.colors.textTertiary : theme.colors.textPrimary)
                .strikethrough(pendingDelete)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: DocsSpacing.spaceXS)
            stateGlyph
            dateLabel
        }
        .padding(.leading, DocsSpacing.space3xs)
        .padding(.trailing, DocsSpacing.spaceXS)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { onOpen?() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityInputLabels([title])
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onOpen?() }
    }

    @ViewBuilder
    private var stateGlyph: some View {
        if pendingDelete {
            MaterialSymbol(.delete, size: 14)
                .foregroundStyle(theme.colors.gray350)
        } else if pendingSync {
            MaterialSymbol(.cloud_off, size: 14)
                .foregroundStyle(theme.colors.gray350)
        } else if offlineAvailable {
            MaterialSymbol(.cloud_done, size: 14)
                .foregroundStyle(theme.colors.gray350)
        } else if let icon = docRowReachIndicatorIcon(reach: reach) {
            MaterialSymbol(icon, size: 14)
                .foregroundStyle(theme.colors.textTertiary)
        }
    }

    @ViewBuilder
    private var dateLabel: some View {
        if !date.isEmpty {
            Text(date)
                .font(DocsFont.caption)
                .foregroundStyle(selected ? theme.colors.sidebarSelectionDateInk : theme.colors.textTertiary)
                .lineLimit(1)
                .layoutPriority(1)
        }
    }
}

#Preview {
    VStack(spacing: 0) {
        DocRow(emoji: "📄", title: "Q3 Planning", pinned: true, reach: .restricted, date: "3 days ago")
        DocRow(emoji: "📊", title: "Roadmap", reach: .authenticated, date: "Yesterday")
        DocRow(title: "Public notes", reach: .public, date: "Last week")
        // The two sync states, and the overlap: a locally-created row while the whole screen
        // is offline is both, and must read as pending.
        DocRow(
            emoji: "📥", title: "Cached copy", reach: .restricted, date: "1 hour ago",
            offlineAvailable: true)
        DocRow(emoji: "✏️", title: "Written on the plane", reach: .restricted, date: "Just now", pendingSync: true)
        DocRow(
            emoji: "✏️", title: "Offline and unsynced", reach: .restricted, date: "Just now",
            offlineAvailable: true, pendingSync: true)
        DocRow(
            emoji: "🗑️", title: "Deleted while offline", reach: .restricted, date: "Just now",
            pendingDelete: true)
    }
    .environment(LocalizationStore())
}

#Preview("Selected (Mac sidebar)") {
    VStack(spacing: 0) {
        DocRow(emoji: "📄", title: "Q3 Planning", pinned: true, reach: .restricted, date: "3 days ago")
        DocRow(
            emoji: "📊", title: "Roadmap", reach: .authenticated, date: "Yesterday",
            excerpt: "Milestones for the next two quarters", pageCount: 3, selected: true)
        DocRow(title: "Public notes", reach: .public, date: "Last week")
    }
    .padding(.horizontal, DocsSpacing.gutter)
    .background(DocsColor.surfaceSunken)
    .environment(LocalizationStore())
    // The sidebar canvas is what gives the selected row its own selection token.
    .environment(\.docsCanvasRole, .sidebar)
}

#Preview("iPad sidebar") {
    VStack(spacing: 0) {
        DocRow(
            title: "Chromatic Evolution in Monet's Work", reach: .public, date: "3d ago", pageCount: 4, selected: true)
        DocRow(title: "Research notes", date: "1h ago", offlineAvailable: true, excerpt: "Notes from the visit")
        DocRow(
            title: "Interviews", date: "2d ago", excerpt: "Notes from the visit", pageCount: 1,
            highlightQuery: "visit")
    }
    .frame(width: 260)
    .background(DocsColor.surfaceSunken)
    .environment(LocalizationStore())
    .environment(\.docsCanvasRole, .sidebar)
}

#Preview("Selected (Mac sidebar, dark)") {
    VStack(spacing: 0) {
        DocRow(emoji: "📄", title: "Q3 Planning", reach: .restricted, date: "3 days ago", selected: true)
        DocRow(title: "Public notes", reach: .public, date: "Last week")
    }
    .padding(.horizontal, DocsSpacing.gutter)
    .background(DocsColor.surfaceSunken)
    .environment(LocalizationStore())
    .environment(\.docsCanvasRole, .sidebar)
    .preferredColorScheme(.dark)
}

/// The stacked layout, which only appears at accessibility text sizes — the
/// branch a title would otherwise truncate to "Q…" in.
#Preview("Accessibility size") {
    VStack(spacing: 0) {
        DocRow(emoji: "📄", title: "Q3 Planning", pinned: true, reach: .restricted, date: "3 days ago")
        DocRow(emoji: "📊", title: "Roadmap", reach: .authenticated, date: "Yesterday")
        DocRow(title: "Public notes", reach: .public, date: "Last week")
        DocRow(
            emoji: "🗑️", title: "Deleted while offline", reach: .restricted, date: "Just now",
            pendingDelete: true)
    }
    .environment(LocalizationStore())
    .dynamicTypeSize(.accessibility3)
}

/// The new pending-deletion state in dark. A `textTertiary` title with a strikethrough and a
/// `gray350` glyph has a different contrast story from the light half, and a token's dark
/// counterpart existing is not proof it reads correctly beside one.
#Preview("Pending deletion (dark)") {
    VStack(spacing: 0) {
        DocRow(emoji: "📄", title: "Q3 Planning", pinned: true, reach: .restricted, date: "3 days ago")
        DocRow(
            emoji: "🗑️", title: "Deleted while offline", reach: .restricted, date: "Just now",
            pendingDelete: true)
    }
    .background(DocsColor.surfacePage)
    .environment(LocalizationStore())
    .preferredColorScheme(.dark)
}

/// The Ledger rows: tinted tile, a title that may use two lines, one line of the document's
/// text, and the sub-page count badge.
#Preview("Ledger rows") {
    VStack(spacing: 0) {
        DocRow(
            emoji: "📝", title: "Meeting notes 31 Oct", reach: .restricted, date: "Yesterday",
            excerpt: "Decided to ship page chips on Friday, then revisit the theme picker.",
            tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        DocRow(
            title: "Trip to Chiang Mai: flights, hotels, the long list of things to book before December",
            reach: .authenticated, date: "Thu", excerpt: "Flights booked, need hotel near Nimman", pageCount: 4,
            tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        DocRow(
            title: "Reading notes", pinned: true, reach: .public, date: "Wed", pageCount: 1,
            tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        DocRow(
            emoji: "🗑️", title: "Deleted while offline", date: "Just now", pendingDelete: true,
            excerpt: "Struck through", pageCount: 2)
    }
    .environment(LocalizationStore())
}

#Preview("Ledger rows (dark)") {
    VStack(spacing: 0) {
        DocRow(
            title: "Trip to Chiang Mai", date: "Thu", excerpt: "Flights booked, need hotel near Nimman",
            pageCount: 4, tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        DocRow(
            emoji: "📝", title: "Meeting notes 31 Oct", date: "Yesterday",
            excerpt: "Decided to ship page chips on Friday",
            tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    }
    .background(DocsColor.surfacePage)
    .environment(LocalizationStore())
    .preferredColorScheme(.dark)
}

#Preview("Ledger rows (accessibility size)") {
    DocRow(
        title: "Trip to Chiang Mai", date: "Thu", excerpt: "Flights booked, need hotel near Nimman",
        pageCount: 4, tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000002")
    )
    .environment(LocalizationStore())
    .dynamicTypeSize(.accessibility3)
}

/// The Mac sidebar's compact rows: one 32pt line each, the selected one filled and medium. The
/// disclosure slot is drawn by the caller (`SidebarDisclosure`).
#Preview("Mac sidebar rows") {
    VStack(spacing: 0) {
        MacSidebarRow(selected: true) {
            Color.clear.frame(width: SidebarPageTreeLayout.disclosureWidth)
            MacSidebarDocRow(
                emoji: "📙", title: "Activities.next", date: "3d ago", selected: true,
                accessibilityLabel: "Activities.next, 3d ago")
        }
        MacSidebarRow {
            Color.clear.frame(width: SidebarPageTreeLayout.disclosureWidth)
            MacSidebarDocRow(
                emoji: "🤖", title: "Schrift", reach: .authenticated, date: "Yesterday",
                accessibilityLabel: "Schrift, Shared with organization, Yesterday")
        }
        MacSidebarRow {
            Color.clear.frame(width: SidebarPageTreeLayout.disclosureWidth)
            MacSidebarDocRow(
                title: "iOS feed redesign", reach: .public, date: "Last week",
                accessibilityLabel: "iOS feed redesign, Public, Last week")
        }
        MacSidebarRow {
            Color.clear.frame(width: SidebarPageTreeLayout.disclosureWidth)
            MacSidebarDocRow(
                emoji: "✏️", title: "Written on the plane", date: "Just now", pendingSync: true,
                accessibilityLabel: "Written on the plane, On this device, Just now")
        }
    }
    .padding(.horizontal, DocsSpacing.gutter)
    .background(DocsColor.surfaceSunken)
    .environment(LocalizationStore())
}

#Preview("Mac sidebar rows (dark)") {
    VStack(spacing: 0) {
        MacSidebarRow(selected: true) {
            Color.clear.frame(width: SidebarPageTreeLayout.disclosureWidth)
            MacSidebarDocRow(
                emoji: "📙", title: "Activities.next", date: "3d ago", selected: true,
                accessibilityLabel: "Activities.next, 3d ago")
        }
        MacSidebarRow {
            Color.clear.frame(width: SidebarPageTreeLayout.disclosureWidth)
            MacSidebarDocRow(
                title: "iOS feed redesign", reach: .public, date: "Last week",
                accessibilityLabel: "iOS feed redesign, Public, Last week")
        }
    }
    .padding(.horizontal, DocsSpacing.gutter)
    .background(DocsColor.surfaceSunken)
    .environment(LocalizationStore())
    .preferredColorScheme(.dark)
}
