import SwiftUI

struct SharedScreen: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.docsCanvasRole) private var canvasRole
    @Bindable var viewModel: SharedViewModel
    let serverHost: String
    let serverOrigin: String
    /// `SessionStore.signInGeneration`: a re-login reloads even inside the freshness window.
    let signInGeneration: Int
    var onOpenDocument: (Document) -> Void
    /// The document open beside the list (Mac sidebar). Its row is filled.
    var selectedDocumentID: UUID? = nil
    /// The Mac sidebar's subpages: rows with children expand. Nil elsewhere.
    var tree: PagesTreeViewModel? = nil

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The struck-through row the user tapped, if any — see `pendingDeleteUndoAlert`.
    @State private var documentPendingUndo: Document?
    /// The row whose Delete was tapped in its long-press menu, awaiting confirmation.
    @State private var documentPendingDeleteConfirmation: Document?
    /// The row whose Move was tapped, presenting the destination picker.
    @State private var documentPendingMove: Document?
    @State private var pageActions = DocumentRowPageActions()
    @AppStorage("schrift.workOffline") private var workOffline = false
    /// Display-only debounce of the path/transport offline evidence, so a slow load cannot flash
    /// the banner and push the list down and back. Work Offline is a choice, so it is immediate.
    @State private var offlineStatus = DebouncedStatus()
    private var showsOfflineBanner: Bool { workOffline || offlineStatus.value }
    /// A tab not selected, or a list under a pushed editor, stays alive: the menu bar commands
    /// must not reach it there.
    @State private var isOnScreen = false

    private func subtitle(for document: Document) -> String {
        let date = documentRowDate(document, locale: loc.locale)
        if let name = viewModel.enrichment[document.id]?.sharedByName {
            return loc.format(.shared_subtitle_shared_by, name, date)
        }
        return loc.format(.shared_subtitle_with, date)
    }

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
    }

    @ViewBuilder
    private func sharedRow(_ document: Document) -> some View {
        if macSidebarRowsAreCompact(canvasRole: canvasRole) {
            let parts = docRowTitleParts(document.title, loc: loc)
            let title = parts.title
            let isPendingDelete = viewModel.isDeletePending(document)
            let label = ([title] + (isPendingDelete ? [loc[.docrow_pending_delete]] : []) + [subtitle(for: document)])
                .joined(separator: ", ")
            MacSidebarDocRow(
                emoji: parts.emoji,
                title: title,
                reach: document.linkReach,
                date: documentRowDate(document, locale: loc.locale),
                pendingDelete: isPendingDelete,
                tintSeed: document.id,
                selected: document.id == selectedDocumentID,
                accessibilityLabel: label,
                onOpen: {
                    if isPendingDelete {
                        documentPendingUndo = document
                    } else {
                        onOpenDocument(document)
                    }
                }
            )
        } else {
            SharedRow(
                title: loc.documentTitle(document.title),
                subtitle: subtitle(for: document),
                sharedByName: viewModel.enrichment[document.id]?.sharedByName,
                memberNames: viewModel.enrichment[document.id]?.memberNames ?? [],
                // Reading the predicate in this body registers the
                // `@Observable` dependency, so the row strikes through
                // (and un-strikes on undo) with no list fetch.
                pendingDelete: viewModel.isDeletePending(document),
                pendingDeleteLabel: loc[.docrow_pending_delete],
                selected: document.id == selectedDocumentID,
                onTap: {
                    if viewModel.isDeletePending(document) {
                        documentPendingUndo = document
                    } else {
                        onOpenDocument(document)
                    }
                }
            )
        }
    }

    private func hasServerSubpages(_ document: Document) -> Bool {
        (tree?.hasServerChildren(document) ?? (document.numchild > 0))
            || viewModel.saveCoordinator?.hasReceivedSubpages(document.id) == true
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DocsSpacing.spaceBase) {
                Group {
                    if let errorKey = viewModel.errorKey {
                        let error = loadErrorPresentation(for: errorKey)
                        HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                            Text(loc[error.textKey])
                                .font(DocsFont.footnote)
                                .foregroundStyle(theme.colors.danger)
                            Spacer(minLength: 0)
                            if error.canRetry {
                                // The Mac has no pull to refresh: the same load, as a button.
                                DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small) {
                                    Task { await viewModel.refresh() }
                                }
                            }
                        }
                        .padding(.horizontal, DocsSpacing.gutter)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .animation(reduceMotion ? nil : .snappy, value: viewModel.errorKey)

                // A subpage that failed to load (Mac sidebar).
                if let treeErrorKey = tree?.errorKey {
                    Text(loc[treeErrorKey])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                        .announcedToVoiceOver(loc[treeErrorKey])
                        .padding(.horizontal, DocsSpacing.gutter)
                }

                // Per-list gate: spinner only while fetching a list with no
                // local copy; never claim "0 documents" for a list that is
                // simply not yet known (the banner/error above conveys that).
                if viewModel.showsLoadingPlaceholder {
                    // Skeleton rows rather than a spinner: the handoff's
                    // loading rule for lists, and it says "rows are coming"
                    // where a spinner only says "wait".
                    SkeletonList(shape: .shared)
                        .padding(.horizontal, DocsSpacing.gutter)
                } else if viewModel.showsEmptyState {
                    // The footer's explanation moves into the empty state rather than sitting
                    // under a "0 documents" header.
                    ContentUnavailableView {
                        Label {
                            Text(loc[.shared_empty_title])
                        } icon: {
                            MaterialSymbol(.group, size: 52)
                        }
                    } description: {
                        Text(loc[.shared_footer_with])
                    }
                    .padding(.top, DocsSpacing.spaceXL)
                } else if viewModel.showsDocumentList && !viewModel.documents.isEmpty {
                    // Flat, per the handoff: an uppercase count eyebrow over
                    // rows drawn straight on the page, with no grouped card
                    // around them — matching Home's sections rather than the
                    // boxed list this used to be.
                    VStack(alignment: .leading, spacing: 0) {
                        // The server's total, not the rows loaded so far: the list pages.
                        Text(
                            loc.plural(
                                viewModel.documentCount, one: .shared_count_one,
                                other: .shared_count_other,
                                two: .shared_count_two, few: .shared_count_few
                            )
                            .uppercased()
                        )
                        .font(DocsFont.footnote.weight(.semibold))
                        .foregroundStyle(theme.colors.textTertiary)
                        .docsTracking(DocsTypographySpec.footnote, DocsTracking.eyebrow)
                        .padding(.horizontal, DocsSpacing.spaceXS)
                        .padding(.bottom, DocsSpacing.space3xs)
                        .accessibilityAddTraits(.isHeader)

                        ForEach(viewModel.documents) { document in
                            let actions = rowActions(document)
                            MacSidebarRow(
                                selected: document.id == selectedDocumentID,
                                compact: macSidebarRowsAreCompact(canvasRole: canvasRole)
                            ) {
                                // Every row keeps the slot, so a leaf's icon lines up with its siblings'.
                                if let tree {
                                    SidebarDisclosure(
                                        tree: tree, document: document, hasChildren: tree.hasChildren(document))
                                }
                                sharedRow(document)
                                    // The long-press menu Home's rows have, on the same verbs. On the row, not the disclosure arrow.
                                    .swipeActionsContextMenu(actions) { $0.handler() }
                                    .accessibilityActions {
                                        ForEach(actions) { action in
                                            Button(action.label, action: action.handler)
                                        }
                                    }
                            }
                            if let tree {
                                SidebarSubpages(
                                    tree: tree, parent: document, selectedDocumentID: selectedDocumentID,
                                    onOpen: onOpenDocument, onOpenPendingDelete: { documentPendingUndo = $0 },
                                    menuActions: { rowActions($0) })
                            }
                        }
                        LoadMoreFooter(state: viewModel.loadMoreState, shape: .shared) {
                            Task { await viewModel.loadMore() }
                        }
                    }
                    // Rows glide when a revalidation changes the list rather than snapping, and
                    // each batch of accesses answers crossfades its avatars in the same way.
                    .animation(reduceMotion ? nil : .snappy, value: viewModel.documents.map(\.id))
                    .animation(reduceMotion ? nil : .snappy, value: viewModel.enrichment)
                    // Matches Home's section rhythm before the footer.
                    .padding(.bottom, DocsSpacing.spaceSM)
                    .padding(.horizontal, DocsSpacing.gutter)
                    // ↑/↓ through the sidebar on the Mac, as Home's list does.
                    .sidebarArrowKeys(enabled: canvasRole == .sidebar) { step in
                        guard
                            let next = adjacentDocument(
                                in: navigableListRows(viewModel.documents, tree: tree),
                                from: selectedDocumentID, step: step,
                                skipping: viewModel.isDeletePending)
                        else { return false }
                        onOpenDocument(next)
                        return true
                    }
                }

                if !viewModel.showsEmptyState {
                    Text(loc[.shared_footer_with])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.textTertiary)
                        // The same left edge as the count eyebrow above the rows, on Home's margins.
                        .padding(.horizontal, DocsSpacing.gutter + DocsSpacing.spaceXS)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, DocsSpacing.spaceBase)
            .padding(.bottom, DocsSpacing.spaceBase)
            // Here, not on the error's own text: a retry that fails again is spoken again.
            .announcedToVoiceOver(viewModel.errorKey.map { loc[loadErrorPresentation(for: $0).textKey] })
        }
        .refreshable {
            // Unstructured on purpose: SwiftUI can cancel the refresh action's own task while
            // the list updates under it, and a cancelled fetch is no answer at all. The pull
            // still awaits the load, so the spinner holds until it lands.
            await Task { await viewModel.refresh() }.value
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
        .documentRowPageActions(
            pageActions, saveCoordinator: viewModel.saveCoordinator, openDocumentID: selectedDocumentID,
            onOpen: onOpenDocument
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
        .navigationTitle(macSidebarNavigationTitle(loc[.shared_title], isMac: DocsPlatform.isMac))
        .navigationSubtitle(DocsPlatform.isMac ? "" : serverHost)
        .onAppear {
            isOnScreen = true
            viewModel.isOnScreen = true
        }
        .onDisappear {
            isOnScreen = false
            viewModel.isOnScreen = false
        }
        .focusedSceneValue(
            \.reloadScreen,
            reloadAction(isOnScreen: isOnScreen, isLoading: viewModel.isLoading) {
                Task { await viewModel.refresh() }
            }
        )
        .task(
            id: SharedViewModel.LoadKey(token: viewModel.availability.token, sessionGeneration: signInGeneration)
        ) {
            await viewModel.loadIfStale(sessionGeneration: signInGeneration)
        }
    }
}

#Preview {
    SharedScreen(
        viewModel: SharedViewModel(client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)),
        serverHost: "docs.llun.dev", serverOrigin: "https://docs.llun.dev",
        signInGeneration: 0,
        onOpenDocument: { _ in }
    )
    .environment(LocalizationStore())
}
