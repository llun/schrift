import SwiftUI

/// VoiceOver label for a page's disclosure chevron: includes the page title so swiping past
/// sibling chevrons names which branch each button expands or collapses.
func pagesDisclosureAccessibilityLabel(
    isExpanded: Bool, title: String, expandLabel: String, collapseLabel: String
) -> String {
    let action = isExpanded ? collapseLabel : expandLabel
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? action : "\(action), \(trimmed)"
}

enum PagesTreeLayout {
    /// Panel width from the handoff. Capped against the screen on a narrow
    /// device so the drawer can never cover everything behind it — the scrim
    /// has to stay tappable.
    static let panelWidth: CGFloat = 306
    static let maxWidthFraction: CGFloat = 0.85
    /// Indent per level, from the handoff.
    static let indentPerLevel: CGFloat = 18
    /// The disclosure column. A tap target, not a glyph size — the chevron stays
    /// small. Leaves reserve the same width so titles line up down the level.
    static let disclosureWidth: CGFloat = DocsSpacing.rowMinHeight

    static func width(availableWidth: CGFloat) -> CGFloat {
        min(panelWidth, availableWidth * maxWidthFraction)
    }
}

/// The editor's document tree — the handoff's `DocTreePanel`, as a leading
/// slide-in drawer over a scrim.
///
/// It shows the whole tree around the open document: its ancestors up to the highest one the
/// account can read, their siblings, and the open page itself — marked with the sidebar's
/// selection fill — expanded over its own subpages, expandable to any depth. So a parent or a
/// sibling is one tap away instead of a trip through the toolbar. When no tree answers (an older
/// server, offline, a page that exists only on this device) it is rooted at the open page under
/// its pinned root row, exactly as before.
///
/// Levels load lazily and cache-first, so a document you have already opened has its level
/// available offline.
struct PagesTreeDrawer: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: PagesTreeViewModel
    let rootTitle: String
    /// False when the root is a page the server says is gone: there is no parent to file a
    /// new page under, so the footer offers none.
    var showsNewPage: Bool = true
    var onOpen: (Document) -> Void
    var onCreated: (Document) -> Void = { _ in }
    var onClose: () -> Void
    /// A row's Delete swipe action was tapped. The *editor* owns the confirmation alert, not
    /// the drawer: an alert presented from inside a view that is itself a transitioning
    /// overlay is fragile, and the editor already hosts the sibling undo alert.
    var onRequestDelete: (Document) -> Void = { _ in }
    /// A row's Move swipe action was tapped. The editor owns the picker sheet for the same
    /// reason it owns the delete alert: presenting one from inside a transitioning overlay is
    /// fragile, and the drawer would take the sheet down with itself as it closes.
    var onRequestMove: (Document) -> Void = { _ in }
    /// Copy link and Duplicate for a row's menu; the editor owns their alert and toast too.
    var pageActions: (Document) -> [SwipeRevealAction] = { _ in [] }
    /// A struck-through row's "Keep this document".
    var onUndoPendingDelete: (Document) -> Void = { _ in }
    /// How open the drawer is, 0 to 1 (a little over while it stretches past open). The panel's
    /// position and the scrim's opacity both follow it, so a finger can hold it anywhere between.
    var progress: CGFloat = 1
    /// What a drag on the scrim or the header's title reports — the open drawer pushed back out.
    /// The rows are left out on purpose: their own leftward swipe reveals Move and Delete. So is
    /// every `Button` (the close button, the Add a subpage footer): a `Button` tracks from
    /// touch-down and can still fire on touch-up after a pan, and the finger lifts over whatever
    /// it started on, since the panel moves with it — a close drag begun on that footer would
    /// create a page.
    var pan = PagesDrawerPanHandlers()

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Which row's swipe strip is open. Drawer-local: it floats over the editor's own list,
    /// and one shared value would let either close the other's strip.
    @State private var swipe = SwipeRevealState<UUID>()

    var body: some View {
        GeometryReader { proxy in
            let width = PagesTreeLayout.width(availableWidth: proxy.size.width)
            ZStack(alignment: .leading) {
                // The scrim: tapping anywhere outside the panel closes it, which
                // is the gesture people reach for before the close button. It is a
                // layer under the panel rather than the space beside it, so it stays
                // tappable where a half-open panel has not reached yet.
                // `.contentShape` and the gestures sit before `.ignoresSafeArea` so
                // the hit area covers the safe-area strips the scrim paints too
                // (never above the toolbar, since `pagesDrawerBleedEdges` omits top).
                // Hidden from accessibility so VoiceOver meets only the header close
                // button instead of two controls with the same name.
                theme.colors.surfaceScrim
                    .opacity(pagesDrawerScrimOpacity(progress: progress))
                    .contentShape(Rectangle())
                    .onTapGesture { onClose() }
                    .gesture(closeGesture)
                    // Below the toolbar only: the panel it shades starts there too (B5).
                    .ignoresSafeArea(edges: pagesDrawerBleedEdges)
                    .accessibilityHidden(true)

                panel(width: width)
                    .offset(
                        x: pagesDrawerPanelOffset(
                            progress: progress, panelWidth: width, leadingSafeArea: proxy.safeAreaInsets.leading)
                            * directionSign)
            }
        }
    }

    private var directionSign: CGFloat { layoutDirection == .rightToLeft ? -1 : 1 }

    private var closeGesture: PagesDrawerPanGesture {
        PagesDrawerPanGesture(mode: .close, isRightToLeft: layoutDirection == .rightToLeft, handlers: pan)
    }

    private func panel(width: CGFloat) -> some View {
        // Read once: `rows` is derived from the view model's levels, and the list body and the
        // animation key below must describe the same snapshot.
        let rows = viewModel.rows
        return VStack(spacing: 0) {
            header
            Divider().overlay(theme.colors.borderDefault)

            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        // The pinned root row is the fallback, not a second header: once the whole
                        // tree is here the open page is one of its rows, marked instead.
                        if !viewModel.showsWholeTree {
                            rootRow
                        }
                        ForEach(rows) { row in
                            treeRow(row)
                        }
                        if let errorKey = viewModel.errorKey {
                            Text(loc[errorKey])
                                .font(DocsFont.footnote)
                                .foregroundStyle(theme.colors.danger)
                                .announcedToVoiceOver(loc[errorKey], repeatInterval: 1)
                                .padding(.horizontal, DocsSpacing.spaceSM)
                                .padding(.top, DocsSpacing.spaceXS)
                        } else if !rows.contains(where: { $0.document.id != viewModel.rootID })
                            && !viewModel.loading.contains(viewModel.rootID)
                        {
                            Text(loc[.pages_empty])
                                .font(DocsFont.footnote)
                                .foregroundStyle(theme.colors.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, DocsSpacing.spaceSM)
                                .padding(.top, DocsSpacing.spaceXS)
                        }
                    }
                    // Pages glide in when the cached level is replaced by the fetched one (and on
                    // expand/collapse) instead of snapping. The loading spinner shares the
                    // chevron's fixed 22pt slot, so it never shifts a row.
                    .animation(reduceMotion ? nil : .snappy, value: rows.map(\.id))
                    .padding(.horizontal, DocsSpacing.spaceXS)
                    .padding(.vertical, DocsSpacing.spaceXS)
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { swipe = swipeRevealAfterScrollInteraction(swipe) }
                }
                // The open page sits wherever its ancestors put it, which can be several levels
                // down: opening the drawer shows it rather than the top of the tree. Not on every
                // change of the rows: expanding a branch must not pull the list from under a finger.
                .onChange(of: viewModel.showsWholeTree, initial: true) { _, _ in
                    guard let open = rows.first(where: { $0.document.id == viewModel.rootID }) else {
                        return
                    }
                    scroll.scrollTo(open.id, anchor: .center)
                }
            }

            if showsNewPage {
                newPageButton
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        // Reaches past the leading edge by the most the panel can stretch, so pulling it past
        // open never shows a gap between it and the screen edge.
        .background {
            theme.colors.surfacePage
                .padding(.leading, -PagesDrawerMetrics.overshootLimit)
                .ignoresSafeArea(edges: pagesDrawerBleedEdges)
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(theme.colors.borderDefault).frame(width: 0.5)
        }
        // The scrim covers the editor and the panel covers what is left: VoiceOver's escape
        // gesture closes the drawer, as Escape and the header's close button do, and until it
        // closes VoiceOver stays inside the panel instead of reading the page behind it.
        .accessibilityAction(.escape) { onClose() }
        .accessibilityAddTraits(.isModal)
    }

    private var header: some View {
        HStack(spacing: 0) {
            // The close drag covers the title and the space beside it, padding included, but not
            // the close button (see `pan`). The title area is as tall as the button, so the
            // header is draggable top to bottom everywhere except the button itself.
            HStack {
                Text(loc[.pages_title])
                    .font(DocsFont.headline)
                    .foregroundStyle(theme.colors.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.leading, DocsSpacing.spaceBase)
            .frame(minHeight: DocsSpacing.rowMinHeight)
            .padding(.vertical, DocsSpacing.space2xs)
            .contentShape(Rectangle())
            .gesture(closeGesture)

            IconButton(icon: .left_panel_close, label: loc[.pages_close], action: onClose)
                // Escape (a hardware keyboard, the Mac) closes the drawer like this button.
                .keyboardShortcut(.cancelAction)
                .padding(.trailing, DocsSpacing.space2xs)
                .padding(.vertical, DocsSpacing.space2xs)
        }
    }

    /// The open document, pinned above its subpages and always selected, for the drawer that is
    /// rooted at it — no tree answered, so there is nothing above this page to draw. It is the
    /// document behind the drawer.
    private var rootRow: some View {
        let parts = docRowTitleParts(rootTitle, loc: loc)
        return HStack(spacing: DocsSpacing.spaceXS) {
            DocIcon(emoji: parts.emoji, size: 18)
            Text(parts.title)
                .font(DocsFont.subhead.weight(.semibold))
                .foregroundStyle(theme.colors.textBrand)
                .lineLimit(
                    docRowTitleLineLimit(hasDetailLine: false, isStacked: rowUsesStackedLayout(dynamicTypeSize)))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DocsSpacing.spaceSM)
        .padding(.vertical, DocsSpacing.spaceXS)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .background(theme.colors.accentTint, in: RoundedRectangle(cornerRadius: DocsRadius.md))
        .padding(.bottom, DocsSpacing.space3xs)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isSelected)
    }

    private func treeRow(_ row: PagesTreeRow) -> some View {
        let isOpenPage = row.document.id == viewModel.rootID
        // The editor's own title, not the tree's snapshot of it: the open page can be renamed
        // while this drawer is on screen, and its row is the page behind the drawer.
        let parts = docRowTitleParts(isOpenPage ? rootTitle : row.document.title, loc: loc)
        let rowTitle = parts.title
        let label =
            isDeletePending(row)
            ? "\(rowTitle), \(loc[.docrow_pending_delete])"
            : rowTitle

        return HStack(spacing: DocsSpacing.space3xs) {
            // **Outside the swipe wrapper**, deliberately: the chevron is its own control, and
            // wrapping it would let a swipe that began on it fight the disclosure tap.
            disclosure(row)

            // **A tap gesture, not a `Button`** — the same conversion `SubpageRow` took, and
            // for the same reason: this row is wrapped in `SwipeRevealRow`, and a `Button`'s
            // gesture starts on touch-down and can still fire on touch-up after a horizontal
            // swipe, so swiping a page would open it. Only the *title* converts — the
            // disclosure chevron beside it stays a `Button` and stays outside the swipe
            // wrapper, so expanding a branch is never swallowed by the gesture.
            SwipeRevealRow(
                id: row.document.id,
                state: $swipe,
                // Delete only: a drawer row renders no pinned state, so a Pin action would
                // succeed with nothing here to show for it. Nor does the open page or anything
                // above it carry Delete — see `PagesTreeViewModel.isOnPath`.
                actions: documentRowSwipeActions(
                    isPendingDelete: isDeletePending(row),
                    isLocalDocument: viewModel.isLocalDocument(row.document),
                    isOffline: viewModel.isOffline,
                    isFavorite: row.document.isFavorite,
                    offersPin: false,
                    offersDelete: !viewModel.isOnPath(row.document),
                    abilities: row.document.abilities,
                    pageActions: pageActions(row.document),
                    keepLabel: loc[.pending_delete_undo],
                    pinLabel: loc[.options_pin],
                    unpinLabel: loc[.options_unpin],
                    moveLabel: loc[.options_move],
                    deleteLabel: loc[.options_delete],
                    onKeep: { onUndoPendingDelete(row.document) },
                    onTogglePin: {},
                    onMove: { onRequestMove(row.document) },
                    onDelete: { onRequestDelete(row.document) }),
                accessibilityLabel: label,
                // The open page is the page behind this drawer: its row closes the drawer rather
                // than opening what is already open.
                onActivate: { isOpenPage ? onClose() : onOpen(row.document) }
            ) {
                HStack(spacing: DocsSpacing.spaceXS) {
                    DocIcon(emoji: parts.emoji, size: 16)
                    Text(rowTitle)
                        .font(isOpenPage ? DocsFont.subhead.weight(.semibold) : DocsFont.subhead)
                        // Read **here**, in the body, not only in the tap handler: a predicate
                        // called from `onOpen` registers no `@Observable` dependency, so the
                        // row would keep drawing as an ordinary page while tapping it popped
                        // an undo alert about a deletion nothing on screen had announced.
                        .foregroundStyle(
                            isDeletePending(row)
                                ? theme.colors.textTertiary
                                : isOpenPage ? theme.colors.textBrand : theme.colors.textPrimary
                        )
                        .strikethrough(isDeletePending(row))
                        .lineLimit(
                            docRowTitleLineLimit(hasDetailLine: false, isStacked: rowUsesStackedLayout(dynamicTypeSize))
                        )
                    Spacer(minLength: 0)
                    if isDeletePending(row) {
                        MaterialSymbol(.delete, size: 14)
                            .foregroundStyle(theme.colors.gray350)
                    }
                }
                // Fill the row's height before taking the tap shape: a label is
                // only as tall as its text, so without this the row *looks* 44pt
                // but only its middle strip opens the page.
                //
                // Safe here, unlike the editor's save-status row, which had to
                // swap the same modifier for a `minHeight:` floor: an unbounded
                // max fills whatever it is *proposed*, and these rows sit in a
                // `ScrollView`, which proposes an unspecified height along its
                // scroll axis — so the row resolves to its ideal 44pt instead of
                // claiming the drawer. Don't "fix" this to match that one; do
                // reach for the floor in any stack that hands down a concrete
                // height. See `docs/standards/design-system.md`'s tap-target rule.
                .frame(maxHeight: .infinity)
                .modifier(PagesTreeRowFill(isOpenPage: isOpenPage, besideChevron: true))
                .contentShape(Rectangle())
                .onTapGesture { if isOpenPage { onClose() } else { onOpen(row.document) } }
            }
            // The label and the `.isButton` trait now live on `SwipeRevealRow`, which
            // collapses this subtree with `children: .ignore` — still on the **title**, not
            // the row, so the disclosure chevron beside it keeps its own element and its own
            // label rather than being renamed or swallowed.
            // The same collapse takes the title's own input label with it, so Voice Control's name
            // for this row is restored here.
            .accessibilityInputLabels([rowTitle])
            // The page behind the drawer says so, as the sidebar's selected row does.
            .accessibilityAddTraits(isOpenPage ? [.isSelected] : [])
        }
        .padding(.leading, CGFloat(row.depth) * PagesTreeLayout.indentPerLevel)
        .modifier(PagesTreeRowFill(isOpenPage: isOpenPage))
        .padding(.horizontal, DocsSpacing.space3xs)
        .frame(minHeight: DocsSpacing.rowMinHeight)
    }

    /// Whether this row's document is waiting to be deleted. Wraps the view model so the
    /// three places the row consults it cannot drift apart.
    private func isDeletePending(_ row: PagesTreeRow) -> Bool {
        viewModel.isDeletePending(row.document)
    }

    /// The arrow is its own control: tapping it expands, tapping the title opens
    /// the page. Collapsing a branch shouldn't navigate away from what you are
    /// reading.
    @ViewBuilder
    private func disclosure(_ row: PagesTreeRow) -> some View {
        if row.hasChildren {
            let actionLabel = loc[row.isExpanded ? .pages_collapse : .pages_expand]
            let disclosureLabel = pagesDisclosureAccessibilityLabel(
                isExpanded: row.isExpanded, title: title(of: row.document),
                expandLabel: loc[.pages_expand], collapseLabel: loc[.pages_collapse])
            Button {
                Task { await viewModel.toggle(row.document) }
            } label: {
                Group {
                    if viewModel.loading.contains(row.document.id) && !row.isExpanded {
                        ProgressView().controlSize(.mini)
                    } else {
                        MaterialSymbol(.chevron_right, size: 18)
                            .foregroundStyle(theme.colors.textTertiary)
                            .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                    }
                }
                // The glyph keeps its small visual box; the tap target around it
                // is the full 44pt, per `IconButton` — a chevron this size is
                // otherwise a quarter of the area iOS asks for.
                .frame(width: 22, height: 22)
                .frame(width: PagesTreeLayout.disclosureWidth, height: DocsSpacing.rowMinHeight)
                .clipShape(Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(disclosureLabel)
            .accessibilityInputLabels(
                disclosureLabel == actionLabel ? [actionLabel] : [actionLabel, disclosureLabel])
        } else {
            // Keeps titles on one vertical line whether or not a node has
            // children.
            Color.clear.frame(width: PagesTreeLayout.disclosureWidth, height: 22)
        }
    }

    private var newPageButton: some View {
        // Gated only on the root being gone (`showsNewPage`). Neither being offline nor the
        // root being unsynced stops this: `addPage` mints locally in both cases, and the
        // replay POSTs a parent before the page that names it. With the native editor on and
        // no saved server setup it mints nothing: under an unsent root it shows
        // `create.needs_online`, and a failed POST keeps its error.
        VStack(spacing: 0) {
            Divider().overlay(theme.colors.borderDefault)
            Button {
                Task {
                    if let created = await viewModel.addPage(under: viewModel.rootID) {
                        onCreated(created)
                    }
                }
            } label: {
                HStack(spacing: DocsSpacing.spaceXS) {
                    MaterialSymbol(.add, size: 20)
                    Text(loc[.editor_add_subpage])
                        .font(DocsFont.subhead.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(theme.colors.textBrand)
                .padding(.horizontal, DocsSpacing.spaceSM)
                .padding(.vertical, DocsSpacing.spaceSM)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isAddingPage)
        }
    }

    private func title(of document: Document) -> String {
        docRowTitleParts(document.title, loc: loc).title
    }
}

// MARK: - Preview

/// Seeds the children cache and turns "work offline" on, so the catalog renders
/// a real tree through the real code path without a network or a stub client.
@MainActor
private func previewViewModel(variant: String) -> PagesTreeViewModel {
    let suiteName = "PagesTreeDrawerPreview.\(variant)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    defaults.set(true, forKey: "schrift.workOffline")

    func document(_ title: String, numchild: Int = 0) -> Document {
        Document(
            id: UUID(), title: title, excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false,
            depth: 1, numchild: numchild, path: "0001",
            createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)
    }

    let rootID = UUID()
    let guide = document("Onboarding guide", numchild: 2)
    let cache = DocumentChildrenCacheStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
    cache.save([guide, document("Release notes"), document("")], for: rootID)
    cache.save([document("Week one"), document("Week two", numchild: 1)], for: guide.id)

    let viewModel = PagesTreeViewModel(
        rootID: rootID,
        client: DocsAPIClient(baseURL: URL(string: "https://docs.example.org/api/v1.0/")!),
        cache: cache,
        userDefaults: defaults)
    return viewModel
}

#Preview("Pages tree") {
    let viewModel = previewViewModel(variant: "expanded")
    PagesTreeDrawer(viewModel: viewModel, rootTitle: "Team handbook", onOpen: { _ in }, onClose: {})
        .task {
            await viewModel.loadRoot()
            if let first = viewModel.rows.first(where: \.hasChildren) {
                await viewModel.toggle(first.document)
            }
        }
        .environment(LocalizationStore())
}

#Preview("Pages tree — dark, offline") {
    let viewModel = previewViewModel(variant: "offline")
    PagesTreeDrawer(
        viewModel: viewModel, rootTitle: "Team handbook", onOpen: { _ in }, onClose: {}
    )
    .task { await viewModel.loadRoot() }
    .environment(LocalizationStore())
    .preferredColorScheme(.dark)
}

/// The fill behind a tree row: a soft accent on the open page's, clear on the rest. Used twice,
/// because the title's `SwipeRevealRow` paints an opaque background over whatever is behind it: on
/// the title inside that row (`besideChevron`, so only its trailing corners are round), and on the
/// whole row.
///
/// A shape *view*, never `.background(_:in:)`: that one hands its shape to the backgrounds inside
/// it, which rounds the swipe row's opaque one and shows the hidden Delete in its corners.
struct PagesTreeRowFill: ViewModifier {
    @Environment(\.docsTheme) private var theme
    let isOpenPage: Bool
    var besideChevron = false

    func body(content: Content) -> some View {
        let leading = besideChevron ? 0 : DocsRadius.md
        content.background {
            UnevenRoundedRectangle(
                topLeadingRadius: leading, bottomLeadingRadius: leading,
                bottomTrailingRadius: DocsRadius.md, topTrailingRadius: DocsRadius.md, style: .continuous
            )
            .fill(isOpenPage ? theme.colors.accentTint : Color.clear)
        }
    }
}
