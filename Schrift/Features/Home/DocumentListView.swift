import SwiftUI

struct DocumentListView: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.docsCanvasRole) private var canvasRole
    @Bindable var viewModel: HomeViewModel
    let serverHost: String
    let serverOrigin: String
    var onSelect: (Document) -> Void
    /// When set, the search field becomes a read-only shortcut into Home’s Search screen
    /// (compact width). Left nil at regular width, where the field performs inline search.
    var onSearchTap: (() -> Void)? = nil
    /// When set, shows a "New document" nav-bar action that creates and opens a document.
    var onNewDocument: (() -> Void)? = nil
    /// When set, the create-needs-online banner offers a Retry that runs the same
    /// create-and-open flow as the "New document" action.
    var onRetryCreate: (() -> Void)? = nil
    /// The document open beside the list (the iPad and Mac sidebar). Its row is filled, and ↑/↓
    /// move it.
    var selectedDocumentID: UUID? = nil
    /// Opens a page the sidebar's "Add a subpage" just created (title focused). Falls back to
    /// `onSelect`.
    var onOpenCreated: ((Document) -> Void)? = nil
    /// The Mac sidebar's subpages (disclosure arrows, nested rows, right-click menu); nil elsewhere.
    var tree: PagesTreeViewModel? = nil
    /// See `EditorView.signInGeneration`: a re-login asks the inline field's question again.
    var signInGeneration: Int = 0

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("schrift.workOffline") private var workOffline = false
    /// The struck-through row the user tapped, if any — see `pendingDeleteUndoAlert`.
    @State private var documentPendingUndo: Document?
    /// The row whose Delete swipe action was tapped, awaiting confirmation.
    @State private var documentPendingDeleteConfirmation: Document?
    /// The row whose Move swipe action was tapped, presenting the destination picker. No
    /// confirmation alert accompanies it: picking a destination is itself the deliberate step,
    /// and a move is reversible in a way a deletion is not.
    @State private var documentPendingMove: Document?
    @State private var pageActions = DocumentRowPageActions()
    /// Which row's swipe strip is open. List-wide, so opening one closes the rest.
    @State private var swipe = SwipeRevealState<UUID>()
    /// Bumped by the Search documents command to focus the inline field.
    @State private var searchFocusRequest = 0
    /// A tab not selected, or a list under a pushed editor, stays alive: the menu bar commands
    /// must not reach it there.
    @State private var isOnScreen = false

    private var isOffline: Bool { viewModel.isOffline || workOffline }
    /// Display-only: the path/transport evidence is debounced so a slow or flaky load cannot
    /// flash the banner and shove the list down and back; Work Offline is a choice, so immediate.
    @State private var offlineStatus = DebouncedStatus()
    private var showsOfflineBanner: Bool { workOffline || offlineStatus.value }

    /// Rows in the order they are shown, for ↑/↓; none while the skeleton stands in for them.
    private var navigableDocuments: [Document] {
        if viewModel.isLoading { return [] }
        let rows =
            isSearchShown
            ? viewModel.searchResults : viewModel.pinnedDocuments + viewModel.recentDocuments
        return navigableListRows(rows, tree: tree)
    }

    /// The inline field searches inline offline too, over the documents on this device — the
    /// same search the compact shortcut's Search screen makes.
    private var isSearchShown: Bool {
        !viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The menu bar's Search documents: the compact shortcut opens Search, the inline field takes
    /// focus.
    private var searchDocumentsCommand: (() -> Void)? {
        if let onSearchTap { return onSearchTap }
        return { searchFocusRequest += 1 }
    }

    /// The error banner's words, for VoiceOver.
    private var errorAnnouncement: String? {
        viewModel.errorKey.map { errorKey in
            let text = loc[loadErrorPresentation(for: errorKey).textKey]
            return viewModel.errorDetail.map { "\(text). \($0)" } ?? text
        }
    }

    /// Identity of what the Pinned and Recent sections show; the animation trigger.
    private var listIDs: [UUID] {
        viewModel.pinnedDocuments.map(\.id) + viewModel.recentDocuments.map(\.id)
    }

    private func hasServerSubpages(_ document: Document) -> Bool {
        (tree?.hasServerChildren(document) ?? (document.numchild > 0))
            || viewModel.saveCoordinator.hasReceivedSubpages(document.id)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                searchField
                    .padding(.bottom, DocsSpacing.spaceBase + DocsSpacing.space4xs)

                Group {
                    if let errorKey = viewModel.errorKey {
                        let error = loadErrorPresentation(for: errorKey)
                        HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                            VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                                Text(loc[error.textKey])
                                    .font(DocsFont.footnote)
                                    .foregroundStyle(theme.colors.danger)
                                if let errorDetail = viewModel.errorDetail {
                                    Text(errorDetail)
                                        .font(DocsFont.footnote)
                                        .foregroundStyle(theme.colors.textSecondary)
                                }
                            }
                            Spacer(minLength: 0)
                            if error.canRetry {
                                // The Mac has no pull to refresh: the same load, as a button.
                                DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small) {
                                    Task { await viewModel.refresh() }
                                }
                            } else if viewModel.errorKey == .create_needs_online, let onRetryCreate {
                                DocsButton(
                                    title: loc[.common_retry], variant: .secondary, size: .small,
                                    action: onRetryCreate)
                            }
                            // Through `IconButton` rather than a bare 13pt glyph:
                            // it keeps the small visual box but floors the tap
                            // target at `controlHeight`, which a footnote-sized close cross
                            // came nowhere near on its own.
                            IconButton(
                                icon: .close,
                                label: loc[.home_dismiss_error],
                                size: .small,
                                action: viewModel.dismissError)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, DocsSpacing.spaceXS)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .animation(reduceMotion ? nil : .snappy, value: viewModel.errorKey)

                // A subpage that failed to load or to be created (Mac sidebar).
                if let treeErrorKey = tree?.errorKey {
                    Text(loc[treeErrorKey])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                        .announcedToVoiceOver(loc[treeErrorKey])
                        .padding(.bottom, DocsSpacing.spaceXS)
                }

                // Rows only, so a click in the search field keeps the field's focus.
                content
                    .sidebarArrowKeys(enabled: canvasRole == .sidebar) { step in
                        guard
                            let next = adjacentDocument(
                                in: navigableDocuments, from: selectedDocumentID, step: step,
                                skipping: viewModel.isDeletePending)
                        else { return false }
                        onSelect(next)
                        return true
                    }
            }
            // Rows glide when a revalidation adds, removes or reorders them (and when the
            // Pinned header appears) instead of snapping. Keyed on the fetched lists only —
            // never on search results, which change per keystroke and would feel laggy.
            .animation(reduceMotion ? nil : .snappy, value: listIDs)
            .padding(.top, DocsSpacing.space3xs)
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.bottom, DocsSpacing.spaceBase)
            .announcedToVoiceOver(errorAnnouncement)
        }
        .refreshable {
            // Unstructured on purpose: SwiftUI can cancel the refresh action's own task while
            // the list updates under it, and a cancelled fetch is no answer at all. The pull
            // still awaits the load, so the spinner holds until it lands.
            await Task { await viewModel.refresh() }.value
        }
        // Scrolling dismisses an open strip, as it does in a system list. Guarded inside
        // `swipeRevealAfterScrollInteraction` so a swipe that nudges the scroll view —
        // which it will, the two gestures being simultaneous — does not close its own.
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { swipe = swipeRevealAfterScrollInteraction(swipe) }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if showsOfflineBanner {
                OfflineBanner(note: loc[.offline_note])
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: showsOfflineBanner)
        .onChange(of: viewModel.offlineStatusEvidence, initial: true) { _, raw in offlineStatus.update(raw) }
        // Claim the full width the removed NavBar used to define, or the
        // screen sizes to its widest child and starves the title.
        .frame(maxWidth: .infinity)
        .background(canvasRole == .sidebar ? theme.colors.surfaceSunken : theme.colors.surfacePage)
        .pendingDeleteUndoAlert(for: $documentPendingUndo) { document in
            viewModel.undoPendingDelete(document)
        }
        .deleteConfirmationAlert(
            for: $documentPendingDeleteConfirmation,
            hasLocalSubpages: { viewModel.hasLocalSubpages($0) },
            hasServerSubpages: hasServerSubpages
        ) { document in
            Task { await viewModel.deleteDocument(document) }
        }
        // `.sheet(item:)` keys the picker to the row it was opened from; `MoveDocumentSheet`
        // owns the view model in `@State` so a re-render of this list cannot swap it out from
        // under an open sheet.
        .documentRowPageActions(
            pageActions, saveCoordinator: viewModel.saveCoordinator, openDocumentID: selectedDocumentID,
            onOpen: onSelect
        )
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
        // System chrome, not a drawn bar: the large title collapses on scroll,
        // the server host rides along as the subtitle, and on iOS 26 the bar
        // picks up Liquid Glass and its scroll-edge effect for free.
        .navigationTitle(macSidebarNavigationTitle(loc[.home_title], isMac: DocsPlatform.isMac))
        .navigationSubtitle(DocsPlatform.isMac ? "" : serverHost)
        .toolbar {
            if let onNewDocument {
                ToolbarItem(placement: .topBarTrailing) {
                    NewDocumentToolbarButton(action: onNewDocument)
                        .disabled(viewModel.isCreatingDocument)
                }
                .macTitleBarItem()
            }
        }
        .task(id: viewModel.availability.token) {
            await viewModel.loadIfStale()
        }
        // A superseded keystroke's search is cancelled with its task, as the pushed Search screen's
        // is, so only the text on screen is ever answered.
        .task(
            id: SidebarSearchRequest(
                query: viewModel.searchQuery, availability: viewModel.availability.token,
                signInGeneration: signInGeneration, signedInUserID: viewModel.signedInUserID)
        ) {
            await viewModel.search()
        }
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .focusedSceneValue(\.newDocument, isOnScreen && !viewModel.isCreatingDocument ? onNewDocument : nil)
        .focusedSceneValue(\.searchDocuments, isOnScreen ? searchDocumentsCommand : nil)
        .focusedSceneValue(
            \.reloadScreen,
            reloadAction(isOnScreen: isOnScreen, isLoading: viewModel.isLoading) {
                Task { await viewModel.refresh() }
            })
    }

    @ViewBuilder
    private var searchField: some View {
        VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
            if let onSearchTap {
                Button(action: onSearchTap) {
                    HStack(spacing: DocsSpacing.spaceXS) {
                        MaterialSymbol(.search, size: 20)
                            .foregroundStyle(theme.colors.textTertiary)
                        Text(loc.format(.home_search_placeholder, serverHost))
                            .font(DocsFont.callout)
                            .foregroundStyle(theme.colors.textTertiary)
                        Spacer()
                    }
                    .padding(.horizontal, DocsSpacing.spaceSM)
                    .frame(minHeight: DocsSpacing.rowMinHeight)
                    .background(theme.colors.surfaceSunken)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                // The native button combines its text label; an accessibility wrapper
                // here would expose a second nested button on iPhone.
                // Offline it still opens Search, which then looks through this device's documents.
                .accessibilityHint(viewModel.availability.isOffline ? loc[.search_offline_local_only] : "")
            } else {
                SearchField(
                    text: $viewModel.searchQuery, placeholder: loc[.home_search_documents],
                    focusRequest: searchFocusRequest
                )
                .accessibilityHint(viewModel.availability.isOffline ? loc[.search_offline_local_only] : "")
            }
            // The inline field is the server's search online and this device's offline, so it
            // stays usable either way; offline it says which of the two it is answering from.
            if viewModel.availability.isOffline, onSearchTap == nil {
                Text(loc[.search_offline_local_only])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.textSecondary)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: viewModel.availability.isOffline)
    }

    @ViewBuilder
    private var content: some View {
        // isLoading is set only via shouldShowLoadingPlaceholder (true first
        // run of the list) — cached rows are never replaced by a spinner while
        // a background revalidation is in flight. The view trusts the VM's
        // single, unit-tested gate rather than re-deriving it here.
        if viewModel.isLoading {
            // Skeleton rows rather than a spinner, the same register the Shared
            // tab uses off the same gate — the handoff's rule is no spinners on
            // lists. No gutter here: the enclosing stack already applies it.
            SkeletonList()
        } else if isSearchShown {
            if searchShowsSkeleton(isSearching: viewModel.isSearching, hasResults: !viewModel.searchResults.isEmpty) {
                // Rows are on their way — this device's matches at once, then the server's. Placeholders
                // only while there is nothing to show; the empty state waits for the answer.
                SkeletonList()
            } else if viewModel.searchResults.isEmpty {
                if viewModel.errorKey == nil, !viewModel.isSearching {
                    let wording = searchEmptyWording(query: viewModel.searchQuery, loc: loc)
                    ContentUnavailableView {
                        Label {
                            Text(wording.title)
                        } icon: {
                            MaterialSymbol(.search_off, size: 52)
                        }
                    } description: {
                        Text(wording.body)
                    }
                }
            } else {
                documentSection(
                    title: searchResultsCountLabel(viewModel.searchResults.count, loc: loc),
                    documents: viewModel.searchResults,
                    loadMoreState: viewModel.searchLoadMoreState,
                    onLoadMore: { Task { await viewModel.loadMoreSearchResults() } })
            }
        } else if !viewModel.showsPinnedSection && viewModel.recentDocuments.isEmpty {
            // Keyed to what will actually render (both sections empty), so an
            // empty list never leaves a silent blank area below the controls.
            // The empty state may only claim "No documents yet" for a *known*
            // list — a never-fetched list (e.g. a fresh install under Work
            // Offline) shows nothing; the offline banner or error text above
            // conveys the state.
            if viewModel.errorKey == nil && viewModel.isCurrentListKnown {
                ContentUnavailableView {
                    Label {
                        Text(loc[.home_empty_title])
                    } icon: {
                        MaterialSymbol(.description, size: 52)
                    }
                } description: {
                    Text(loc[.home_empty_body])
                }
            }
        } else {
            if viewModel.showsPinnedSection {
                documentSection(
                    title: loc[.home_section_pinned], icon: .push_pin, filled: true,
                    shelf: pinnedShelfIsEnabled(canvasRole: canvasRole, dynamicTypeSize: dynamicTypeSize),
                    documents: viewModel.pinnedDocuments)
            }
            documentSection(
                title: loc[.home_section_recent],
                documents: viewModel.recentDocuments,
                loadMoreState: viewModel.recentLoadMoreState,
                onLoadMore: { Task { await viewModel.loadMoreRecent() } }
            )
        }
    }

    /// A flat document section — an icon+label header over hover-highlighted
    /// rows, with no grouped-card border (matches the reference doc list). A paged list passes
    /// its end row's state; the section then also stands while its rows so far are all pinned,
    /// so the next page can still be reached.
    @ViewBuilder
    private func documentSection(
        title: String, icon: MaterialIcon? = nil, filled: Bool = false, shelf: Bool = false,
        documents: [Document], loadMoreState: LoadMoreState = .hidden, onLoadMore: @escaping () -> Void = {}
    ) -> some View {
        if !documents.isEmpty || loadMoreState != .hidden {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: DocsSpacing.space3xs + 1) {
                    if let icon {
                        MaterialSymbol(icon, size: 15, fill: filled, relativeTo: .footnote)
                            .foregroundStyle(theme.colors.textTertiary)
                    }
                    Text(title.uppercased())
                        .font(DocsFont.footnote.weight(.semibold))
                        .docsTracking(DocsTypographySpec.footnote, DocsTracking.eyebrow)
                        .foregroundStyle(theme.colors.textTertiary)
                }
                .padding(.horizontal, DocsSpacing.spaceXS)
                .padding(.bottom, DocsSpacing.space3xs)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)

                // The shelf only ever replaces the Pinned section's rows; the swipe strip and the
                // card's context menu offer the same actions.
                if shelf {
                    pinnedShelf(documents)
                } else {
                    ForEach(documents) { document in
                        documentRow(document)
                    }
                    LoadMoreFooter(state: loadMoreState, onLoadMore: onLoadMore)
                }
            }
            .padding(.bottom, DocsSpacing.spaceSM)
        }
    }

    /// The identity every presentation of a document shares: title without its leading
    /// emoji, that emoji (nil → tinted page glyph), one-line excerpt and the composed
    /// VoiceOver label. Hoisted so the row, its swipe wrapper and the pinned card speak the
    /// identical string.
    private struct RowPresentation {
        let emoji: String?
        let title: String
        let excerpt: String?
        let date: String
        let pageCountLabel: String?
        let opensOffline: Bool
        let label: String
    }

    private func presentation(
        _ document: Document, isLocal: Bool, isPendingDelete: Bool
    ) -> RowPresentation {
        let parts = docRowTitleParts(document.title, loc: loc)
        let title = parts.title
        let excerpt = docRowExcerptText(document.excerpt)
        let date = documentRowDate(document, locale: loc.locale)
        let pageCountLabel = docRowPageCountLabel(document.numchild, loc: loc)
        let opensOffline = isOffline && viewModel.opensOffline(document.id)
        let label = docRowAccessibilityLabel(
            title: title, excerpt: excerpt ?? "", reach: document.linkReach, date: date,
            pageCountLabel: pageCountLabel ?? "", pinned: document.isFavorite,
            pendingSync: isLocal, pendingSyncLabel: loc[.docrow_on_this_device],
            pendingDelete: isPendingDelete, pendingDeleteLabel: loc[.docrow_pending_delete],
            availableOfflineLabel: opensOffline ? loc[.docrow_available_offline] : "",
            pinnedLabel: loc[.docrow_pinned],
            sharedWithOrganizationLabel: loc[.docrow_shared_with_organization],
            publicLabel: loc[.docrow_public])
        return RowPresentation(
            emoji: parts.emoji, title: title, excerpt: excerpt, date: date,
            pageCountLabel: pageCountLabel, opensOffline: opensOffline, label: label)
    }

    /// A horizontal shelf of pinned cards. Keeps the tap/open behaviour of the rows it replaces
    /// and exposes their swipe actions as a context menu and as VoiceOver actions.
    @ViewBuilder
    private func pinnedShelf(_ documents: [Document]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: DocsSpacing.spaceXS) {
                ForEach(documents) { document in
                    pinnedCard(document)
                }
            }
            .padding(.horizontal, DocsSpacing.spaceXS)
            .padding(.vertical, DocsSpacing.space3xs)
        }
        // Cards sit inside the screen gutter, but a card scrolled past it should run to the
        // screen edge instead of being clipped a gutter short of it.
        .scrollClipDisabled()
    }

    @ViewBuilder
    private func pinnedCard(_ document: Document) -> some View {
        let isPendingDelete = viewModel.isDeletePending(document)
        let isLocal = viewModel.isLocalDocument(document)
        let row = presentation(document, isLocal: isLocal, isPendingDelete: isPendingDelete)
        let open = {
            if isPendingDelete {
                documentPendingUndo = document
            } else {
                onSelect(document)
            }
        }
        let actions = documentRowSwipeActions(
            isPendingDelete: isPendingDelete,
            isLocalDocument: isLocal,
            isOffline: viewModel.availability.isOffline,
            isFavorite: document.isFavorite,
            offersPin: true,
            abilities: document.abilities,
            pageActions: pageActions.menu(
                for: document, client: viewModel.client, serverOrigin: serverOrigin,
                saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                availability: viewModel.availability, hasServerSubpages: hasServerSubpages(document), loc: loc),
            keepLabel: loc[.pending_delete_undo],
            pinLabel: loc[.options_pin],
            unpinLabel: loc[.options_unpin],
            moveLabel: loc[.options_move],
            deleteLabel: loc[.options_delete],
            onKeep: { viewModel.undoPendingDelete(document) },
            onTogglePin: { Task { await viewModel.toggleFavorite(document) } },
            onMove: { documentPendingMove = document },
            onDelete: { documentPendingDeleteConfirmation = document })

        PinnedCard(
            emoji: row.emoji,
            title: row.title,
            excerpt: row.excerpt,
            tintSeed: document.id,
            pendingDelete: isPendingDelete,
            accessibilityLabel: row.label,
            onOpen: open
        )
        .swipeActionsContextMenu(actions) { $0.handler() }
        .accessibilityActions {
            ForEach(actions) { action in
                Button(action.label, action: action.handler)
            }
        }
    }

    @ViewBuilder
    private func documentRow(_ document: Document) -> some View {
        // Every predicate is read *here*, in the body, which is what registers the
        // `@Observable` dependency — so a row strikes through, un-strikes, or
        // swaps Pin for Unpin without waiting for a list fetch.
        let isPendingDelete = viewModel.isDeletePending(document)
        let isLocal = viewModel.isLocalDocument(document)
        // Hoisted and handed to both the row and its swipe wrapper: the wrapper
        // collapses with `children: .ignore`, which discards whatever `DocRow`
        // composed, so it has to be given the identical string.
        let row = presentation(document, isLocal: isLocal, isPendingDelete: isPendingDelete)
        // A document on its way out is not opened — the tap offers to keep it
        // instead, which is the only place that choice is still available.
        let open = {
            if isPendingDelete {
                documentPendingUndo = document
            } else {
                onSelect(document)
            }
        }

        // On the Mac sidebar Add a subpage leads: `SwipeRevealRow` turns these into the row's
        // right-click menu and its VoiceOver actions there.
        let actions =
            addSubpageAction(under: document, isLocalDocument: isLocal, isPendingDelete: isPendingDelete)
            + documentRowSwipeActions(
                isPendingDelete: isPendingDelete,
                isLocalDocument: isLocal,
                isOffline: viewModel.availability.isOffline,
                isFavorite: document.isFavorite,
                offersPin: true,
                abilities: document.abilities,
                pageActions: pageActions.menu(
                    for: document, client: viewModel.client, serverOrigin: serverOrigin,
                    saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                    availability: viewModel.availability, hasServerSubpages: hasServerSubpages(document), loc: loc),
                keepLabel: loc[.pending_delete_undo],
                pinLabel: loc[.options_pin],
                unpinLabel: loc[.options_unpin],
                moveLabel: loc[.options_move],
                deleteLabel: loc[.options_delete],
                onKeep: { viewModel.undoPendingDelete(document) },
                onTogglePin: { Task { await viewModel.toggleFavorite(document) } },
                onMove: { documentPendingMove = document },
                onDelete: { documentPendingDeleteConfirmation = document })

        VStack(alignment: .leading, spacing: 0) {
            MacSidebarRow(
                selected: document.id == selectedDocumentID,
                compact: macSidebarRowsAreCompact(canvasRole: canvasRole) && !isSearchShown
            ) {
                // Every row keeps the slot, so a leaf's icon lines up with its siblings'.
                if let tree {
                    SidebarDisclosure(tree: tree, document: document, hasChildren: tree.hasChildren(document))
                }
                listRow(
                    document, isPendingDelete: isPendingDelete, isLocal: isLocal, row: row, actions: actions,
                    open: open)
            }
            if let tree {
                SidebarSubpages(
                    tree: tree, parent: document, selectedDocumentID: selectedDocumentID,
                    onOpen: onSelect,
                    onOpenPendingDelete: { documentPendingUndo = $0 },
                    menuActions: { subpageActions($0, tree: tree) })
            }
        }
    }

    /// Add a subpage, for a row's actions in the Mac sidebar; none elsewhere, while a delete is
    /// queued, or where the server says this document cannot take a child (`childrenCreate` — a
    /// read-only page). A locally-created document keeps it: a sub-page under a local parent
    /// mints a second record the replay sends once the parent has a server id, which is why the
    /// record's own dictionary says false.
    private func addSubpageAction(
        under document: Document, isLocalDocument: Bool, isPendingDelete: Bool
    ) -> [SwipeRevealAction] {
        guard let tree, !isPendingDelete, isLocalDocument || document.abilities.childrenCreate else { return [] }
        return [
            SwipeRevealAction(id: "subpage", icon: .add, label: loc[.editor_add_subpage]) {
                addSubpage(under: document, tree: tree)
            }
        ]
    }

    /// A subpage's right-click menu: Add a subpage, Move and Delete (no Pin: the row shows none).
    private func subpageActions(_ document: Document, tree: PagesTreeViewModel) -> [SwipeRevealAction] {
        let isPendingDelete = tree.isDeletePending(document)
        let isLocal = viewModel.isLocalDocument(document)
        return addSubpageAction(under: document, isLocalDocument: isLocal, isPendingDelete: isPendingDelete)
            + documentRowSwipeActions(
                isPendingDelete: isPendingDelete,
                isLocalDocument: isLocal,
                isOffline: viewModel.availability.isOffline,
                isFavorite: document.isFavorite,
                offersPin: false,
                abilities: document.abilities,
                pageActions: pageActions.menu(
                    for: document, client: viewModel.client, serverOrigin: serverOrigin,
                    saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                    availability: viewModel.availability, hasServerSubpages: hasServerSubpages(document), loc: loc),
                keepLabel: loc[.pending_delete_undo],
                pinLabel: loc[.options_pin],
                unpinLabel: loc[.options_unpin],
                moveLabel: loc[.options_move],
                deleteLabel: loc[.options_delete],
                onKeep: { viewModel.undoPendingDelete(document) },
                onTogglePin: {},
                onMove: { documentPendingMove = document },
                onDelete: { documentPendingDeleteConfirmation = document })
    }

    /// Creates a subpage, shows it under its parent and opens it.
    private func addSubpage(under parent: Document, tree: PagesTreeViewModel) {
        Task {
            guard let child = await tree.addPage(under: parent.id) else { return }
            (onOpenCreated ?? onSelect)(child)
            await tree.reload(parentID: parent.id)
        }
    }

    @ViewBuilder
    private func listRow(
        _ document: Document, isPendingDelete: Bool, isLocal: Bool, row: RowPresentation,
        actions: [SwipeRevealAction], open: @escaping () -> Void
    ) -> some View {
        // Search results keep the full row: its excerpt says why a document matched.
        if macSidebarRowsAreCompact(canvasRole: canvasRole) && !isSearchShown {
            MacSidebarDocRow(
                emoji: row.emoji,
                title: row.title,
                reach: document.linkReach,
                date: row.date,
                offlineAvailable: row.opensOffline,
                pendingSync: isLocal,
                pendingDelete: isPendingDelete,
                tintSeed: document.id,
                selected: document.id == selectedDocumentID,
                accessibilityLabel: row.label,
                onOpen: open
            )
            .swipeActionsContextMenu(actions) { $0.handler() }
            .accessibilityActions {
                ForEach(actions) { action in
                    Button(action.label, action: action.handler)
                }
            }
        } else {
            SwipeRevealRow(
                id: document.id,
                state: $swipe,
                actions: actions,
                accessibilityLabel: row.label,
                onActivate: open
            ) {
                DocRow(
                    emoji: row.emoji,
                    title: row.title,
                    pinned: document.isFavorite,
                    reach: document.linkReach,
                    date: row.date,
                    offlineAvailable: row.opensOffline,
                    // Created here and not yet on the server — the one row state the
                    // user can act on (it is why the document is missing from the web).
                    pendingSync: isLocal,
                    // Deleted here, not yet sent.
                    pendingDelete: isPendingDelete,
                    excerpt: row.excerpt,
                    pageCount: document.numchild,
                    tintSeed: document.id,
                    // Search results highlight what matched, as the pushed Search screen's do.
                    highlightQuery: isSearchShown ? viewModel.searchQuery : nil,
                    selected: document.id == selectedDocumentID,
                    onOpen: open
                )
            }
            // The wrapper collapses the row with `children: .ignore`, dropping DocRow's own trait.
            .accessibilityAddTraits(document.id == selectedDocumentID ? .isSelected : [])
            // …and its input label with the rest of the subtree: Voice Control opens the row by
            // its name, which the composed label above never spells out on its own.
            .accessibilityInputLabels([row.title])
        }
    }
}

/// The document ↑ (`step` -1) or ↓ (`step` 1) moves to from `current`; with none open, ↓
/// starts at the top and ↑ at the bottom. Nil at either end, which leaves the key unhandled.
/// `skipping` rows (pending deletion) are passed over: selecting one offers Keep, not the document.
func adjacentDocument(
    in shown: [Document], from current: UUID?, step: Int, skipping: (Document) -> Bool = { _ in false }
) -> Document? {
    let documents = shown.filter { $0.id == current || !skipping($0) }
    guard let current, let index = documents.firstIndex(where: { $0.id == current }) else {
        return step > 0 ? documents.first : documents.last
    }
    return documents.indices.contains(index + step) ? documents[index + step] : nil
}

/// The rows ↑/↓ moves through: `documents` with each expanded one's visible subpages under it, in
/// the order the sidebar draws them.
@MainActor
func navigableListRows(_ documents: [Document], tree: PagesTreeViewModel?) -> [Document] {
    guard let tree else { return documents }
    return documents.flatMap { document in
        guard tree.isExpanded(document.id) else { return [document] }
        return [document] + tree.rows(under: document.id).map(\.document)
    }
}

extension View {
    /// ↑/↓ through the sidebar on the Mac; elsewhere this does nothing.
    @ViewBuilder
    func sidebarArrowKeys(enabled: Bool, move: @escaping (Int) -> Bool) -> some View {
        #if targetEnvironment(macCatalyst)
            if enabled { modifier(SidebarArrowKeys(move: move)) } else { self }
        #else
            self
        #endif
    }
}

/// A click in the list gives it keyboard focus, so the arrows reach it; once the editor has
/// focus they move the caret there instead.
private struct SidebarArrowKeys: ViewModifier {
    let move: (Int) -> Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .simultaneousGesture(TapGesture().onEnded { focused = true })
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                move(press.key == .upArrow ? -1 : 1) ? .handled : .ignored
            }
    }
}

/// A template image lets the system toolbar recognize an icon-only action,
/// rather than sizing the Material Symbols text glyph as a wider text button.
struct NewDocumentToolbarButton: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.docsCanvasRole) private var canvasRole
    var action: () -> Void

    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        Button(action: action) {
            ToolbarIcon(.add)
        }
        .buttonBorderShape(.circle)
        .accessibilityLabel(loc[.home_newdoc])
        .accessibilityInputLabels([loc[.home_newdoc]])
        .help(loc[.home_newdoc])
        .toolbarIconTint()
    }
}

#Preview {
    NavigationStack {
        DocumentListView(
            viewModel: HomeViewModel(client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)),
            serverHost: "docs.llun.dev", serverOrigin: "https://docs.llun.dev",
            onSelect: { _ in },
            onNewDocument: {}
        )
    }
    .environment(LocalizationStore())
}

/// What the sidebar's inline field searches for: the text on screen, the availability it is matched
/// under (a reconnect re-reads this device's documents), and whose documents they are.
private struct SidebarSearchRequest: Hashable {
    let query: String
    let availability: OnlineAvailability.Token
    let signInGeneration: Int
    let signedInUserID: UUID?
}
