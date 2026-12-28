import SwiftUI

/// The picker with its view model owned in `@State`, for the two surfaces that present it from
/// a `.sheet(item:)`.
///
/// The view model may **not** be built inline in that closure. `MoveDocumentSheetView.viewModel`
/// is a stored property, so SwiftUI re-running the sheet's content builder — which a parent
/// re-render does, and both presenters re-render constantly — would swap in a fresh model with
/// no destinations, while the presented view's identity is unchanged so its `.task` never runs
/// again: an open picker would empty itself and stay empty. Owning it here keeps
/// `.sheet(item:)`'s per-document identity *and* survives the re-render, which is the same rule
/// the editor's Options and Share models follow.
struct MoveDocumentSheet: View {
    @Environment(\.docsTheme) private var theme
    @State private var viewModel: MoveDocumentViewModel

    init(
        client: DocsAPIClient,
        document: Document,
        saveCoordinator: DocumentSaveCoordinator?,
        signedInUser: SignedInUserStore,
        availability: OnlineAvailability
    ) {
        _viewModel = State(
            initialValue: MoveDocumentViewModel(
                client: client, documentID: document.id, row: document,
                saveCoordinator: saveCoordinator, signedInUser: signedInUser, availability: availability))
    }

    var body: some View {
        MoveDocumentSheetView(viewModel: viewModel)
    }
}

/// Pick where a document should live: the top level, or any page that can take a child.
///
/// A flat, boxless list under the shared `SheetHeader`, like every other list-bearing sheet
/// here — no card, no dividers, structure from an eyebrow label and spacing.
///
/// There is no confirmation step, deliberately: choosing a destination *is* the deliberate
/// act, and a move is not destructive — the document keeps its content, its sub-pages travel
/// with it, and moving it back is the same two taps.
struct MoveDocumentSheetView: View {
    @Environment(\.docsTheme) private var theme
    /// The rows' icon column, scaled with the text as `ListRow`'s is.
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @Bindable var viewModel: MoveDocumentViewModel
    /// Called once the move has landed, so the presenter can close whatever it was presented
    /// from. The lists themselves are updated by the coordinator's announcement, not here.
    var onMoved: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: loc[.move_title], closeLabel: loc[.common_close], onClose: { dismiss() })

            if let errorKey = viewModel.errorKey {
                let announcement = viewModel.errorDetail.map { "\(loc[errorKey]). \($0)" } ?? loc[errorKey]
                HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                    VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                        Text(loc[errorKey])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.danger)
                        if let errorDetail = viewModel.errorDetail {
                            Text(errorDetail)
                                .font(DocsFont.footnote)
                                .foregroundStyle(theme.colors.textSecondary)
                        }
                    }
                    .announcedToVoiceOver(announcement, repeatInterval: 1)
                    Spacer(minLength: 0)
                    // Only a failed load has a load to repeat: a refused move is retried by
                    // picking another destination, which the list below still offers.
                    if errorKey == .move_error_load {
                        DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small) {
                            Task { await viewModel.retryFailedLoad() }
                        }
                    }
                }
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.bottom, DocsSpacing.spaceXS)
            }

            SearchField(text: $viewModel.query, placeholder: loc[.move_search])
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.bottom, DocsSpacing.spaceXS)

            ScrollView {
                VStack(spacing: 0) {
                    // A spinner while a load is in flight or a move is being sent —
                    // the body renders before `.task` runs, so without it the empty state
                    // flashes on every open, and an in-flight move would otherwise read as a
                    // frozen sheet.
                    if !viewModel.hasLoaded || viewModel.isLoading || viewModel.isMoving || viewModel.isSearchLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.top, DocsSpacing.spaceMD)
                    }

                    if viewModel.offersHome && !viewModel.isFiltering {
                        ListRow(
                            icon: .description, title: loc[.move_home],
                            action: { Task { await run { await viewModel.moveToHome() } } })
                    }

                    if showsPagesSection {
                        sectionLabel(loc[.pages_title])
                    }

                    if viewModel.isFiltering {
                        ForEach(viewModel.visibleLocalDestinations) { destination in
                            pageRow(destination, depth: 0, hasChildren: false, isExpanded: false)
                        }
                        ForEach(viewModel.searchResults) { destination in
                            pageRow(destination, depth: 0, hasChildren: false, isExpanded: false)
                        }
                    } else {
                        ForEach(viewModel.localDestinations) { destination in
                            pageRow(destination, depth: 0, hasChildren: false, isExpanded: false)
                        }
                        ForEach(viewModel.treeRows) { row in
                            pageRow(
                                row.document, depth: row.depth, hasChildren: row.hasChildren,
                                isExpanded: row.isExpanded)
                        }
                    }

                    // Roots past this page are destinations too. Search is one page (see `search`).
                    if !viewModel.isFiltering {
                        LoadMoreFooter(state: viewModel.loadMoreState) {
                            Task { await viewModel.loadMoreDestinations() }
                        }
                    }

                    if viewModel.isEmpty && !viewModel.isFiltering {
                        Text(loc[.move_empty])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DocsSpacing.gutter)
                            .padding(.top, DocsSpacing.spaceSM)
                    }

                    if viewModel.isSearchEmpty {
                        Text(loc[.search_empty_title])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DocsSpacing.gutter)
                            .padding(.top, DocsSpacing.spaceSM)
                    }
                }
                .padding(.bottom, DocsSpacing.spaceSM)
                // The list alone, never the header: disabling the whole sheet would take the
                // close button with it and leave an in-flight move looking unclosable.
                .disabled(viewModel.isMoving)
            }
        }
        .background(theme.colors.surfacePage)
        .presentationBackground(theme.colors.surfacePage)
        .task {
            // The page's own Options keeps this model between openings.
            viewModel.query = ""
            await viewModel.loadDestinations()
        }
        .task(id: viewModel.query) { await viewModel.search() }
    }

    private var showsPagesSection: Bool {
        if viewModel.isFiltering {
            return !viewModel.visibleLocalDestinations.isEmpty || !viewModel.searchResults.isEmpty
        }
        return !viewModel.localDestinations.isEmpty || !viewModel.destinations.isEmpty
    }

    /// The chevron is its own button, beside the row's, so opening a branch is not the move.
    /// A page that cannot take a child stays dimmed and refuses the tap; its chevron still opens.
    private func pageRow(_ document: Document, depth: Int, hasChildren: Bool, isExpanded: Bool) -> some View {
        let parts = docRowTitleParts(document.title, loc: loc)
        let choosable = viewModel.canChoose(document)
        return HStack(spacing: DocsSpacing.space3xs) {
            disclosure(document, hasChildren: hasChildren, isExpanded: isExpanded, title: parts.title)
            Button {
                Task { await run { await viewModel.move(under: document) } }
            } label: {
                HStack(spacing: DocsSpacing.spaceSM) {
                    if let emoji = parts.emoji {
                        Text(emoji)
                            .font(.system(size: iconWidth * 0.9))
                            .foregroundStyle(choosable ? theme.colors.textPrimary : theme.colors.textTertiary)
                            .frame(width: iconWidth)
                    } else {
                        MaterialSymbol(.description, size: 24)
                            .foregroundStyle(choosable ? theme.colors.textSecondary : theme.colors.textTertiary)
                            .frame(width: iconWidth)
                    }
                    Text(parts.title)
                        .font(DocsFont.body)
                        .foregroundStyle(choosable ? theme.colors.textPrimary : theme.colors.textTertiary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.trailing, DocsSpacing.gutter)
                .frame(maxWidth: .infinity, minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!choosable)
            .accessibilityLabel(parts.title)
        }
        .padding(.leading, DocsSpacing.gutter + CGFloat(depth) * PagesTreeLayout.indentPerLevel)
    }

    @ViewBuilder
    private func disclosure(_ document: Document, hasChildren: Bool, isExpanded: Bool, title: String) -> some View {
        if hasChildren {
            let actionLabel = loc[isExpanded ? .pages_collapse : .pages_expand]
            let disclosureLabel = pagesDisclosureAccessibilityLabel(
                isExpanded: isExpanded, title: title, expandLabel: loc[.pages_expand],
                collapseLabel: loc[.pages_collapse])
            Button {
                Task { await viewModel.toggle(document) }
            } label: {
                Group {
                    if viewModel.loading.contains(document.id) && !isExpanded {
                        ProgressView().controlSize(.mini)
                    } else {
                        MaterialSymbol(.chevron_right, size: 18)
                            .foregroundStyle(theme.colors.textTertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                }
                .frame(width: 22, height: 22)
                .frame(width: PagesTreeLayout.disclosureWidth, height: DocsSpacing.rowMinHeight)
                .clipShape(Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(disclosureLabel)
            .accessibilityInputLabels(disclosureLabel == actionLabel ? [actionLabel] : [actionLabel, disclosureLabel])
        } else {
            // Same width as the chevron, so a leaf's title lines up with its siblings'.
            Color.clear.frame(width: PagesTreeLayout.disclosureWidth, height: 22)
        }
    }

    /// The uppercase eyebrow that gives a sheet's list its structure, since a sheet never
    /// boxes one.
    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(DocsFont.footnote)
            .foregroundStyle(theme.colors.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.top, DocsSpacing.spaceMD)
            .padding(.bottom, DocsSpacing.spaceXS)
            .accessibilityAddTraits(.isHeader)
    }

    /// Run a move and, if it landed, close — telling the presenter, which may have its own
    /// sheet to dismiss behind this one. A failure leaves the sheet up with its error, so the
    /// user can pick somewhere else.
    private func run(_ move: () async -> Void) async {
        await move()
        if viewModel.didMove {
            dismiss()
            onMoved?()
        }
    }
}

#Preview {
    let client = DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)
    let document = Document(
        id: UUID(), title: "Meeting notes", excerpt: nil, abilities: DocumentAbilities(),
        linkReach: .restricted, linkRole: .reader, computedLinkReach: nil, computedLinkRole: nil,
        isFavorite: false, depth: 2, numchild: 0, path: "00010001", createdAt: .now, updatedAt: .now,
        userRole: .owner, creator: nil)
    MoveDocumentSheetView(
        viewModel: MoveDocumentViewModel(client: client, documentID: document.id, row: document)
    )
    .environment(LocalizationStore())
}
