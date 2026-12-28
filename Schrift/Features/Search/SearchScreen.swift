import SwiftUI

struct SearchScreen: View {
    @FocusState private var isSearchFocused: Bool
    @State private var hasOfferedFocus = false
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: SearchViewModel
    let serverHost: String
    let serverOrigin: String
    /// `SessionStore.signInGeneration`: a re-login, which may be another account, searches again
    /// and reads the device's documents afresh. Required, not defaulted — see
    /// `ProfileScreen.signInGeneration`.
    let signInGeneration: Int
    var onOpenDocument: (Document) -> Void

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The struck-through row the user tapped, if any — see `pendingDeleteUndoAlert`.
    @State private var documentPendingUndo: Document?
    /// The row whose Delete was tapped in its long-press menu, awaiting confirmation.
    @State private var documentPendingDeleteConfirmation: Document?
    /// The row whose Move was tapped, presenting the destination picker.
    @State private var documentPendingMove: Document?
    @State private var pageActions = DocumentRowPageActions()

    private var trimmedQuery: String {
        viewModel.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if trimmedQuery.isEmpty {
                    emptyQueryContent
                } else {
                    resultsContent
                }
            }
            // The search field used to be the widest child and set the
            // column width; now that it belongs to the system, the content
            // has to claim the full width itself or it centres.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.top, DocsSpacing.space3xs)
            .padding(.bottom, DocsSpacing.spaceBase)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if viewModel.availability.isOffline {
                // Search keeps working offline, over the documents saved on this device only.
                OfflineBanner(note: loc[.search_offline_local_only])
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: viewModel.availability.isOffline)
        // Claim the full width the removed NavBar used to define, or the
        // screen sizes to its widest child and starves the title.
        .frame(maxWidth: .infinity)
        .background(theme.colors.surfacePage)
        .pendingDeleteUndoAlert(for: $documentPendingUndo) { document in
            viewModel.undoPendingDelete(document)
        }
        .deleteConfirmationAlert(
            for: $documentPendingDeleteConfirmation,
            hasLocalSubpages: { viewModel.hasLocalSubpages($0) },
            hasServerSubpages: {
                $0.numchild > 0 || viewModel.saveCoordinator?.hasReceivedSubpages($0.id) == true
            }
        ) { document in
            Task { await viewModel.deleteDocument(document) }
        }
        .documentRowPageActions(pageActions, saveCoordinator: viewModel.saveCoordinator, onOpen: onOpenDocument)
        .sheet(item: $documentPendingMove) { document in
            MoveDocumentSheet(
                client: viewModel.client, document: document,
                saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                availability: viewModel.availability
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .environment(loc)
        }
        .navigationTitle(loc[.search_title])
        .navigationSubtitle(serverHost)
        // Always expose the system field on this pushed destination; it no longer has
        // a search-role tab to reveal it. Recents and quick access stay as page content
        // rather than becoming `.searchSuggestions`, which would replace the
        // designed empty state with a plain system list.
        .searchable(
            text: $viewModel.query, placement: .navigationBarDrawer(displayMode: .always),
            prompt: loc[.search_placeholder]
        )
        .searchFocused($isSearchFocused)
        // Home's shortcut is drawn as a field, so tapping it means typing. A kept query is
        // results to return to: the keyboard stays away, as it does coming back from a document.
        .task {
            guard !hasOfferedFocus else { return }
            hasOfferedFocus = true
            if viewModel.query.isEmpty { isSearchFocused = true }
        }
        // On-device matching folds case and diacritics with the same locale the rows highlight with.
        .onChange(of: loc.locale, initial: true) {
            viewModel.locale = loc.locale
        }
        .onSubmit(of: .search) {
            Task { await viewModel.submitSearch(signInGeneration: signInGeneration) }
        }
        // The view model outlives the screen and keeps its query, so its on-device index is
        // rebuilt each time Search appears (returning from a document included) and after a
        // re-login, rather than only when the query is cleared; a re-login also retires the
        // previous session's server rows and Quick access at once.
        .onAppear {
            viewModel.beginSession(signInGeneration: signInGeneration)
        }
        .onChange(of: signInGeneration) {
            viewModel.beginSession(signInGeneration: signInGeneration)
        }
        // The account id can arrive after the session began (`/users/me/` without one at
        // sign-in, learned later); its recent searches are only readable once it does.
        .onChange(of: viewModel.signedInUserID) {
            viewModel.reloadRecentSearches()
        }
        .task(id: SearchSessionID(availability: viewModel.availability.token, signInGeneration: signInGeneration)) {
            await viewModel.loadQuickAccess(signInGeneration: signInGeneration)
        }
        // Keyed on the account id as well: a re-login learns it from `/users/me/` only after the
        // session began, and the device's own documents can only be searched once it is known.
        .task(
            id: SearchRequestID(
                query: viewModel.query, availability: viewModel.availability.token,
                signInGeneration: signInGeneration, signedInUserID: viewModel.signedInUserID)
        ) {
            await viewModel.search(signInGeneration: signInGeneration)
        }
    }

    // MARK: - Empty query (recent + quick access)

    @ViewBuilder
    private var emptyQueryContent: some View {
        if !viewModel.recentSearches.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    sectionLabel(loc[.search_recent], icon: .history)
                    Spacer(minLength: DocsSpacing.spaceXS)
                    // Recent searches are only a shortcut, so clearing them asks nothing.
                    DocsButton(title: loc[.search_recent_clear], variant: .tertiary, color: .brand, size: .small) {
                        viewModel.clearRecent()
                    }
                    .accessibilityLabel(loc[.search_recent_clear_label])
                }
                RecentSearchesFlow(terms: viewModel.recentSearches) { term in
                    viewModel.selectRecent(term)
                }
                .padding(.horizontal, DocsSpacing.spaceXS)
            }
        }

        // Quick access is the server's list of pinned documents; offline it is not shown.
        if !viewModel.availability.isOffline {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(loc[.search_quick], icon: .push_pin, filled: true)
                if let errorKey = viewModel.quickAccessErrorKey {
                    errorText(errorKey) {
                        Task { await viewModel.loadQuickAccess(signInGeneration: signInGeneration) }
                    }
                } else if viewModel.quickAccess.isEmpty {
                    Text(loc[.search_quick_empty])
                        .font(DocsFont.subhead)
                        .foregroundStyle(theme.colors.textTertiary)
                } else {
                    documentList(viewModel.quickAccess)
                }
            }
        }
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsContent: some View {
        let resultSet = viewModel.resultSet
        if searchShowsSkeleton(isSearching: viewModel.isSearching, hasResults: !resultSet.isEmpty) {
            // Rows are on their way: placeholders in the shape of the real rows, not a spinner.
            // Results already on screen (the device's own matches included) stay while the
            // server answers or a refined query is in flight.
            SkeletonList(shape: .ledger)
        } else if resultSet.isEmpty, let errorKey = viewModel.errorKey {
            errorText(errorKey, retry: retrySearch(after: errorKey))
        } else if resultSet.isEmpty {
            emptyState
        } else {
            VStack(alignment: .leading, spacing: 18) {
                if !resultSet.server.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        sectionLabel(searchResultsCountLabel(resultSet.server.count, loc: loc), icon: nil)
                        documentList(resultSet.server, highlightQuery: trimmedQuery)
                        // The server's next page; "On this device" below is not paged.
                        LoadMoreFooter(state: viewModel.loadMoreState) {
                            Task { await viewModel.loadMore() }
                        }
                    }
                }
                if !resultSet.localOnly.isEmpty {
                    // Found on this device only: while the server is still answering, or offline,
                    // or because the server did not return them.
                    VStack(alignment: .leading, spacing: 0) {
                        sectionLabel(loc[.search_on_this_device], icon: nil)
                        documentList(resultSet.localOnly, highlightQuery: trimmedQuery)
                    }
                }
                if let errorKey = viewModel.errorKey {
                    // The server failed, but the device still had matches: keep them, say so, and
                    // offer the same search again.
                    HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                        Text(loc[errorKey])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.danger)
                            .announcedToVoiceOver(loc[errorKey], repeatInterval: 1)
                        Spacer(minLength: 0)
                        if let retry = retrySearch(after: errorKey) {
                            DocsButton(
                                title: loc[.common_try_again], variant: .secondary, size: .small, action: retry)
                        }
                    }
                    .padding(.horizontal, DocsSpacing.spaceXS)
                }
            }
        }
    }

    /// A failed request isn't "no matches" — surface the error instead, with the same load as a
    /// button: nothing else on this screen repeats it.
    private func errorText(_ errorKey: L10nKey, retry: (() -> Void)?) -> some View {
        VStack(spacing: DocsSpacing.spaceXS) {
            Text(loc[errorKey])
                .font(DocsFont.subhead)
                .foregroundStyle(theme.colors.danger)
                .multilineTextAlignment(.center)
                .announcedToVoiceOver(loc[errorKey], repeatInterval: 1)
            if let retry {
                DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small, action: retry)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DocsSpacing.spaceLG)
    }

    /// The same search again, for a search that failed: a refused delete or pin shows here too, and
    /// searching again would only hide it.
    private func retrySearch(after errorKey: L10nKey) -> (() -> Void)? {
        guard errorKey == .search_error_search else { return nil }
        return { Task { await viewModel.search(signInGeneration: signInGeneration) } }
    }

    private var emptyState: some View {
        let wording = searchEmptyWording(query: trimmedQuery, loc: loc)
        return VStack(spacing: DocsSpacing.space2xs) {
            MaterialSymbol(.search_off, size: 44)
                .foregroundStyle(theme.colors.gray300)
            Text(wording.title)
                .font(DocsFont.headline)
                .foregroundStyle(theme.colors.textPrimary)
            Text(wording.body)
                .font(DocsFont.subhead)
                .foregroundStyle(theme.colors.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DocsSpacing.space2XL)
        .padding(.horizontal, DocsSpacing.spaceMD)
    }

    // MARK: - Helpers

    /// A row's long-press menu, from the same builder Home's rows use — so the verbs match and
    /// the document's own abilities still decide which of them appear.
    private func rowActions(_ document: Document) -> [SwipeRevealAction] {
        documentRowSwipeActions(
            isPendingDelete: viewModel.isDeletePending(document),
            isLocalDocument: viewModel.isLocalDocument(document),
            isOffline: viewModel.availability.isOffline,
            isFavorite: document.isFavorite,
            offersPin: true,
            abilities: document.abilities,
            pageActions: pageActions.menu(
                for: document, client: viewModel.client, serverOrigin: serverOrigin,
                saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                availability: viewModel.availability,
                hasServerSubpages: document.numchild > 0
                    || viewModel.saveCoordinator?.hasReceivedSubpages(document.id) == true, loc: loc),
            keepLabel: loc[.pending_delete_undo],
            pinLabel: loc[.options_pin],
            unpinLabel: loc[.options_unpin],
            moveLabel: loc[.options_move],
            deleteLabel: loc[.options_delete],
            onKeep: { viewModel.undoPendingDelete(document) },
            onTogglePin: { Task { await viewModel.toggleFavorite(document) } },
            onMove: { documentPendingMove = document },
            onDelete: { documentPendingDeleteConfirmation = document })
    }

    @ViewBuilder
    private func documentList(_ documents: [Document], highlightQuery: String? = nil) -> some View {
        VStack(spacing: 0) {
            ForEach(documents) { document in
                let parts = docRowTitleParts(document.title, loc: loc)
                let actions = rowActions(document)
                DocRow(
                    emoji: parts.emoji,
                    title: parts.title,
                    pinned: document.isFavorite,
                    reach: document.linkReach,
                    date: documentRowDate(document, locale: loc.locale),
                    offlineAvailable: viewModel.availability.isOffline && viewModel.opensOffline(document.id),
                    pendingSync: viewModel.isLocalDocument(document),
                    pendingDelete: viewModel.isDeletePending(document),
                    excerpt: document.excerpt,
                    pageCount: document.numchild,
                    tintSeed: document.id,
                    highlightQuery: highlightQuery,
                    onOpen: {
                        if viewModel.isDeletePending(document) {
                            documentPendingUndo = document
                        } else {
                            viewModel.recordSearch()
                            onOpenDocument(document)
                        }
                    }
                )
                // The long-press menu Home's rows have, on the same verbs.
                .swipeActionsContextMenu(actions) { $0.handler() }
                .accessibilityActions {
                    ForEach(actions) { action in
                        Button(action.label, action: action.handler)
                    }
                }
            }
        }
    }

    private func sectionLabel(_ text: String, icon: MaterialIcon?, filled: Bool = false) -> some View {
        HStack(spacing: DocsSpacing.space3xs + 1) {
            if let icon {
                MaterialSymbol(icon, size: 15, fill: filled, relativeTo: .footnote)
            }
            Text(text.uppercased())
                .font(DocsFont.footnote.weight(.semibold))
                .docsTracking(DocsTypographySpec.footnote, DocsTracking.eyebrow)
        }
        .foregroundStyle(theme.colors.textTertiary)
        .padding(.horizontal, DocsSpacing.spaceXS)
        // Carry a ~4pt gap to the rows below, matching Home's documentSection
        // and the reference (the wrapping VStacks use spacing 0).
        .padding(.bottom, DocsSpacing.space3xs)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Whether the results area shows placeholder rows: a query is in flight and there is nothing to
/// show yet. With results on screen (a refined query) they stay, so the list does not flash.
func searchShowsSkeleton(isSearching: Bool, hasResults: Bool) -> Bool {
    isSearching && !hasResults
}

/// The count header over the results, shared by Search and the sidebar's inline field.
@MainActor
func searchResultsCountLabel(_ count: Int, loc: LocalizationStore) -> String {
    loc.plural(
        count, one: .search_results_one, other: .search_results_other,
        two: .search_results_two, few: .search_results_few)
}

/// What a search with no matches says, shared by Search and the sidebar's inline field: the same
/// outcome worded the same way, rather than the sidebar falling back on the empty list's wording.
struct SearchEmptyWording: Equatable {
    let title: String
    let body: String
}

@MainActor
func searchEmptyWording(query: String, loc: LocalizationStore) -> SearchEmptyWording {
    SearchEmptyWording(title: loc[.search_empty_title], body: loc.format(.search_empty_body, query))
}

private struct SearchSessionID: Hashable {
    let availability: OnlineAvailability.Token
    let signInGeneration: Int
}

private struct SearchRequestID: Hashable {
    let query: String
    let availability: OnlineAvailability.Token
    let signInGeneration: Int
    let signedInUserID: UUID?
}

// MARK: - Recent searches wrap-flow

struct RecentSearchesFlow: View {
    @Environment(\.docsTheme) private var theme
    let terms: [String]
    var onSelect: (String) -> Void

    var body: some View {
        FlowLayout(spacing: DocsSpacing.spaceXS) {
            ForEach(terms, id: \.self) { term in
                Button {
                    onSelect(term)
                } label: {
                    HStack(spacing: DocsSpacing.space2xs) {
                        MaterialSymbol(.history, size: 16)
                            .foregroundStyle(theme.colors.textTertiary)
                        Text(term)
                            .font(DocsFont.subhead)
                            .foregroundStyle(theme.colors.textSecondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, DocsSpacing.spaceSM)
                    .padding(.vertical, 7)
                    .frame(minHeight: DocsSpacing.rowMinHeight)
                    .background(theme.colors.surfaceSunken)
                    .overlay(
                        RoundedRectangle(cornerRadius: DocsRadius.pill)
                            .stroke(theme.colors.borderDefault, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: DocsRadius.pill))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Simple wrap-flow layout

/// A subview's size in the wrap layout: its intrinsic size, never wider than the row it must
/// fit in — a chip longer than the row is clipped to it (its text truncates) rather than
/// running off the screen.
func flowLayoutItemSize(_ intrinsic: CGSize, maxWidth: CGFloat) -> CGSize {
    CGSize(width: min(intrinsic.width, maxWidth), height: intrinsic.height)
}

/// The wrap layout's size for `sizes` in `maxWidth`: subviews flow left to right, wrapping to a
/// new row when the next would not fit, and each row is as tall as its tallest subview.
func flowLayoutSize(sizes: [CGSize], maxWidth: CGFloat, spacing: CGFloat) -> CGSize {
    var rowWidth: CGFloat = 0
    var totalHeight: CGFloat = 0
    var rowHeight: CGFloat = 0

    for intrinsic in sizes {
        let size = flowLayoutItemSize(intrinsic, maxWidth: maxWidth)
        if rowWidth > 0, rowWidth + spacing + size.width > maxWidth {
            totalHeight += rowHeight + spacing
            rowWidth = size.width
            rowHeight = size.height
        } else {
            rowWidth += (rowWidth > 0 ? spacing : 0) + size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
    totalHeight += rowHeight
    return CGSize(width: maxWidth == .infinity ? rowWidth : maxWidth, height: totalHeight)
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        flowLayoutSize(
            sizes: subviews.map { $0.sizeThatFits(.unspecified) },
            maxWidth: proposal.width ?? .infinity, spacing: spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = bounds.minX
        var y: CGFloat = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = flowLayoutItemSize(subview.sizeThatFits(.unspecified), maxWidth: maxWidth)
            if x > bounds.minX, x + size.width > bounds.minX + maxWidth {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

#Preview {
    SearchScreen(
        viewModel: SearchViewModel(client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)),
        serverHost: "docs.llun.dev", serverOrigin: "https://docs.llun.dev",
        signInGeneration: 0,
        onOpenDocument: { _ in }
    )
    .environment(LocalizationStore())
}
