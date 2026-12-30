import SwiftUI
import UIKit

/// Shared banner stack above the document surface across classic and native routes.
struct EditorBannerStack: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LocalizationStore.self) private var loc

    let showsOfflineBanner: Bool
    let hasLocalCopy: Bool
    var limitedNativeOfflineRead: Bool = false
    let hasConflict: Bool
    /// Here and not in the header, which scrolls away with the page. The Mac's title bar never does.
    var saveFailed = false
    var saveFailureDetail: String? = nil
    var saveFailureOffersRetry = true
    var onRetrySave: () -> Void = {}
    let isDocumentPendingDelete: Bool
    /// Undo only where it can act; the banner itself shows whenever the gate holds.
    let canUndoPendingDelete: Bool
    let errorKey: L10nKey?
    let errorDetail: String?
    let onTapConflict: () -> Void
    let onUndoPendingDelete: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if showsOfflineBanner, hasLocalCopy {
                OfflineBanner(
                    note: loc[
                        limitedNativeOfflineRead ? .editor_offline_read_only_native : .editor_offline_local_copy]
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if hasConflict {
                Button(action: onTapConflict) {
                    EditorNoticeLabel(
                        icon: .warning, title: loc[.editor_conflict_pill], foreground: theme.colors.danger)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.top, DocsSpacing.spaceXS)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(loc[.editor_conflict_pill_a11y])
                .announcedToVoiceOver(loc[.editor_conflict_pill_a11y])
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if saveFailed {
                SaveStatusIndicator(
                    display: .retry, failureDetail: saveFailureDetail, failureOffersRetry: saveFailureOffersRetry,
                    onTap: onRetrySave
                )
                .padding(.horizontal, DocsSpacing.spaceSM)
                .background(Capsule().fill(theme.colors.gray050))
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.top, DocsSpacing.spaceXS)
                .frame(maxWidth: .infinity, alignment: .leading)
                .announcedToVoiceOver(loc[.editor_save_failed_a11y])
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if isDocumentPendingDelete {
                VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
                    Text(loc[.editor_pending_delete])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.textSecondary)
                    if canUndoPendingDelete {
                        DocsButton(title: loc[.pending_delete_undo], variant: .secondary, size: .medium) {
                            onUndoPendingDelete()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.top, DocsSpacing.spaceXS)
                .announcedToVoiceOver(loc[.editor_pending_delete])
            } else if let errorKey {
                VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                    Text(loc[errorKey])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                    if let errorDetail {
                        Text(errorDetail)
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.top, DocsSpacing.spaceXS)
                .announcedToVoiceOver(errorDetail.map { "\(loc[errorKey]). \($0)" } ?? loc[errorKey])
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: showsOfflineBanner)
        .animation(reduceMotion ? nil : .snappy, value: hasConflict)
        .animation(reduceMotion ? nil : .snappy, value: saveFailed)
        .animation(reduceMotion ? nil : .snappy, value: errorKey)
    }
}

/// Shared periodic "Synced X ago" / retry caption slot for `EditorDocumentHeader`.
struct EditorSyncCaptionLabel: View {
    @Environment(LocalizationStore.self) private var loc

    let hasUnsavedLocalContent: Bool
    let hasConflict: Bool
    let showsOfflineStatus: Bool
    let controlsOffline: Bool
    let saveState: EditorViewModel.SaveState
    let lastSyncedAt: Date?
    /// The passive caption's colour; nil keeps the caption's own `textTertiary`.
    var passiveColor: Color? = nil
    let onRetry: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let caption = syncCaption(
                hasUnsavedLocalContent: hasUnsavedLocalContent,
                hasConflict: hasConflict,
                isOffline: showsOfflineStatus,
                controlsOffline: controlsOffline,
                saveState: saveState,
                lastSyncedAt: lastSyncedAt,
                now: context.date,
                locale: loc.locale)
            let resolved = resolvedCaption(caption.text)
            SyncCaptionLabel(
                offersRetry: caption.offersRetry,
                text: resolved,
                retryAccessibilityLabel: caption.text == .key(.editor_sync_save_failed)
                    ? loc[.editor_sync_save_failed_a11y] : resolved,
                passiveColor: passiveColor,
                onRetry: onRetry)
        }
    }

    private func resolvedCaption(_ text: SyncCaptionText) -> String {
        switch text {
        case .key(let key): return loc[key]
        case .syncedAgo(let ago): return loc.format(.editor_sync_ago, ago)
        }
    }
}

/// Shared subpages list + "Add a page" section below a document body.
struct EditorSubpagesSection: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc

    let viewModel: EditorViewModel
    /// False on a route that lists no children (a page the server no longer serves): there is
    /// no parent to file a new child under.
    let showsAddSubpage: Bool
    @Binding var subpageSwipe: SwipeRevealState<UUID>
    @Binding var documentPendingUndo: Document?
    @Binding var subpagePendingDeleteConfirmation: Document?
    @Binding var documentPendingMove: Document?
    /// Copy link and Duplicate for a subpage's menu.
    let pageActions: (Document) -> [SwipeRevealAction]
    let onNavigate: (EditorNavigation) -> Void

    var body: some View {
        if let subpages = viewModel.mergedSubpages, !subpages.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(theme.colors.borderDefault)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: DocsSpacing.space2xs) {
                        MaterialSymbol(.account_tree, size: 16)
                            .accessibilityHidden(true)
                        Text(loc.format(.editor_subpages_title_count, subpages.count))
                            .font(DocsFont.footnote.weight(.semibold))
                            .docsTracking(DocsTypographySpec.footnote, DocsTracking.eyebrow)
                    }
                    .textCase(.uppercase)
                    .foregroundStyle(theme.colors.textTertiary)
                    .padding(.horizontal, DocsSpacing.spaceXS)
                    .padding(.bottom, DocsSpacing.space3xs)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)

                    VStack(spacing: 0) {
                        ForEach(subpages) { child in
                            subpageRow(child)
                        }
                    }

                    if showsAddSubpage { addSubpage(quiet: false) }
                }
                .padding(.top, DocsSpacing.spaceBase)
            }
            .padding(.top, DocsSpacing.spaceXL - DocsSpacing.spaceMD)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if showsAddSubpage {
            // A page with none gets the offer alone, without a section around it.
            addSubpage(quiet: true)
                .padding(.top, DocsSpacing.spaceXS)
        }
    }

    private func addSubpage(quiet: Bool) -> some View {
        Button {
            Task {
                if let child = await viewModel.addSubpage() {
                    onNavigate(.created(child))
                }
            }
        } label: {
            HStack(spacing: DocsSpacing.spaceXS) {
                MaterialSymbol(.add, size: quiet ? 20 : 22)
                Text(loc[.editor_add_subpage])
                    .docsScaledFont(size: 15, weight: quiet ? .regular : .semibold, relativeTo: .subheadline)
            }
            .foregroundStyle(quiet ? theme.colors.textSecondary : theme.colors.textBrand)
            .padding(.horizontal, quiet ? 0 : DocsSpacing.spaceXS)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isAddingSubpage)
    }

    private func subpageRow(_ child: Document) -> some View {
        let isPendingDelete = viewModel.isDeletePending(child)
        let trimmed = child.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let childTitle = trimmed.isEmpty ? loc[.common_untitled] : trimmed
        let open: () -> Void = {
            if isPendingDelete {
                documentPendingUndo = child
            } else {
                onNavigate(.open(child))
            }
        }

        return SwipeRevealRow(
            id: child.id,
            state: $subpageSwipe,
            actions: documentRowSwipeActions(
                isPendingDelete: isPendingDelete,
                isLocalDocument: viewModel.isLocalDocument(child),
                isOffline: viewModel.availability.isOffline,
                isFavorite: child.isFavorite,
                offersPin: false,
                abilities: child.abilities,
                pageActions: pageActions(child),
                keepLabel: loc[.pending_delete_undo],
                pinLabel: loc[.options_pin],
                unpinLabel: loc[.options_unpin],
                moveLabel: loc[.options_move],
                deleteLabel: loc[.options_delete],
                onKeep: { viewModel.undoPendingDelete(child) },
                onTogglePin: {},
                onMove: { documentPendingMove = child },
                onDelete: { subpagePendingDeleteConfirmation = child }),
            accessibilityLabel: subpageRowAccessibilityLabel(
                title: childTitle,
                summary: child.excerpt,
                pageCountLabel: docRowPageCountLabel(child.numchild, loc: loc) ?? "",
                pendingDelete: isPendingDelete,
                pendingDeleteLabel: loc[.docrow_pending_delete]),
            onActivate: open
        ) {
            SubpageRow(document: child, pendingDelete: isPendingDelete, onOpen: open)
        }
        // The wrapper collapses the row, so Voice Control's name for it comes from here.
        .accessibilityInputLabels([childTitle])
    }
}

/// Hosts the unified document shell (toolbar, banners, conflict resolution, Pages drawer,
/// Options, Share, header, and subpages) around the `.loading`, `.native`,
/// `.waitingClassicEdits`, `.readOnly`, `.preservedUnavailable` and `.unavailable` routes.
struct NativeDocumentShellView: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let route: NativeEditorOpen.Route
    let nativeOpen: NativeEditorOpen
    let viewModel: EditorViewModel
    /// The opener's value. The header shows `shareViewModel.linkReach`, which Share also changes.
    let reach: LinkReach
    let serverOrigin: String
    let linkRole: LinkRole?
    let pinRow: Document?
    let offlineOverride: Bool
    let onDeleted: (() -> Void)?
    let onOpenDocument: ((Document) -> Void)?
    let onCreatedDocument: ((Document) -> Void)?
    /// Whether the Mac sidebar is open; the pages-tree toolbar button is hidden while it is.
    let sidebarVisible: Bool
    let makeInlinePickerSource: () -> NativeInlinePickerSource
    let onReopenAfterUndo: () async -> Void
    let copyTextToPasteboard: (String) -> Void

    @State private var offlineBannerStatus = DebouncedStatus()
    @State private var isPresentingShareSheet = false
    @State private var isPresentingOptionsSheet = false
    @State private var isPresentingOutline = false
    @State private var pendingOutlineAfterOptions = false
    @State private var pendingFindAfterOptions = false
    @State private var pendingShareAfterOptions = false
    @State private var outlineGate = OutlinePresentationGate()
    @State private var outlineHeldNavigation = OutlineHeldNavigation<EditorNavigation>()
    @State private var outlineFocusesFind = false
    @State private var hidesCompleted = false
    @State private var conflictToResolve: IdentifiedSyncConflict?
    @State private var isConfirmingDiscardWaitingEdits = false
    @State private var toastMessage: ToastMessage?
    @State private var pageActions = DocumentRowPageActions()
    @State private var isPresentingPagesTree = false
    @State private var documentPendingUndo: Document?
    @State private var subpagePendingDeleteConfirmation: Document?
    @State private var drawerPendingDeleteConfirmation: Document?
    @State private var documentPendingMove: Document?
    @State private var subpageSwipe = SwipeRevealState<UUID>()
    @State private var pagesTreeViewModel: PagesTreeViewModel
    @State private var optionsViewModel: OptionsViewModel
    @State private var shareViewModel: ShareViewModel
    @State private var isNativeEditing = false
    #if targetEnvironment(macCatalyst)
        @State private var optionsPresentations: OptionsPresentations
    #endif

    private var editingToastInset: CGFloat { DocsSpacing.rowMinHeight + DocsSpacing.spaceBase }
    private var isOffline: Bool { offlineOverride || viewModel.availability.isOffline }
    private var showsOfflineStatus: Bool { offlineOverride || viewModel.availability.showsOfflineStatus }
    private var showsOfflineBanner: Bool {
        offlineOverride || viewModel.availability.isWorkOffline || offlineBannerStatus.value
    }

    private var isWaitingClassicRoute: Bool {
        if case .waitingClassicEdits = route { return true }
        return false
    }

    private var isOfflineCachedRoute: Bool {
        if case .readOnly(.offlineCached) = route { return true }
        return false
    }

    private var canEditNative: Bool {
        if case .native(let session) = route {
            return session.input != nil && session.isWritable && session.canType
        }
        return false
    }

    private func editUnavailableReason(for session: NativeEditorSession) -> NativeEditUnavailableReason? {
        if session.input != nil {
            // A peer can bring in content this editor cannot author after the
            // open: the session downgrades `canType` and stops taking input,
            // and says so with the reason an open of such a document shows.
            if !session.canType { return unfamiliarReason(for: session) }
            return session.isWritable ? nil : .noEditAccess
        }
        if let reason = nativeOpen.editUnavailableReason {
            return reason
        }
        if !session.canType { return unfamiliarReason(for: session) }
        return nil
    }

    private func unfamiliarReason(for session: NativeEditorSession) -> NativeEditUnavailableReason {
        if let unfamiliar = session.unfamiliarContent {
            return .unfamiliarContent(blockNode: unfamiliar.node, reason: unfamiliar.reason)
        }
        return .unfamiliarContent(
            blockNode: "",
            reason: session.hasUnsupportedRoot ? "unsupported root" : "unsupported markdown")
    }

    private var effectiveNativeEditing: Bool {
        isNativeEditing && canEditNative
    }

    private var nativeSessionIdentity: ObjectIdentifier? {
        if case .native(let session) = route {
            return ObjectIdentifier(session)
        }
        return nil
    }

    private var toastBottomInset: CGFloat {
        if effectiveNativeEditing { return editingToastInset }
        // The find bar is as tall as the formatting bar, in the same place.
        guard case .native(let session) = route, session.navigation.openedFind != nil else { return 0 }
        return editingToastInset
    }

    private var canOpenOutline: Bool {
        if case .native(let session) = route {
            return !session.hasUnsupportedRoot
        }
        return false
    }

    /// Editing always shows every item, so only a page being read offers to hide them.
    private var offersHideCompleted: Bool {
        guard case .native(let session) = route, !effectiveNativeEditing else { return false }
        let _ = session.presentationRevision
        return !session.hasUnsupportedRoot && session.surface.checklistSummary.hasChecklists
    }

    /// The File menu's document actions: the same rows the Mac "…" menu lists, run by the same
    /// actions, so the two surfaces cannot drift on permission, offline or delete rules.
    private var documentMenuActions: MacDocumentMenuActions? {
        #if targetEnvironment(macCatalyst)
            return MacDocumentMenuActions(
                rows: optionsActions(
                    isLocalDocument: optionsViewModel.isLocalDocument, isOffline: isOffline,
                    canOpenOutline: canOpenOutline, canShare: true, abilities: optionsViewModel.abilities),
                pinTitle: optionsViewModel.isFavorite ? .options_unpin : .options_pin,
                run: runDocumentAction)
        #else
            return nil
        #endif
    }

    init(
        route: NativeEditorOpen.Route,
        nativeOpen: NativeEditorOpen,
        viewModel: EditorViewModel,
        reach: LinkReach,
        serverOrigin: String,
        childrenCache: DocumentChildrenCacheStore,
        linkRole: LinkRole?,
        initialIsFavorite: Bool,
        pinRow: Document?,
        isOffline: Bool,
        onDeleted: (() -> Void)?,
        onOpenDocument: ((Document) -> Void)?,
        onCreatedDocument: ((Document) -> Void)?,
        sidebarVisible: Bool = true,
        makeInlinePickerSource: @escaping () -> NativeInlinePickerSource,
        onReopenAfterUndo: @escaping () async -> Void,
        copyTextToPasteboard: @escaping (String) -> Void = { UIPasteboard.general.string = $0 }
    ) {
        self.route = route
        self.nativeOpen = nativeOpen
        self.viewModel = viewModel
        self.reach = reach
        self.serverOrigin = serverOrigin
        self.linkRole = linkRole
        self.pinRow = pinRow
        self.offlineOverride = isOffline
        self.onDeleted = onDeleted
        self.onOpenDocument = onOpenDocument
        self.onCreatedDocument = onCreatedDocument
        self.sidebarVisible = sidebarVisible
        self.makeInlinePickerSource = makeInlinePickerSource
        self.onReopenAfterUndo = onReopenAfterUndo
        self.copyTextToPasteboard = copyTextToPasteboard
        _optionsViewModel = State(
            initialValue: OptionsViewModel(
                client: viewModel.client, documentID: viewModel.documentID, isFavorite: initialIsFavorite,
                saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser, pinRow: pinRow,
                // The editor's own fetched sub-page list, when the opening row carries no count.
                knownServerSubpages: { viewModel.subpages?.isEmpty == false },
                // A copy made from a body the server has not seen silently misses this device's
                // edits, so hand them over first — the same two steps a conflict resolution takes.
                flushPendingSave: { Self.flushPendingSave(viewModel, nativeOpen) }))
        _shareViewModel = State(
            initialValue: ShareViewModel(
                client: viewModel.client, documentID: viewModel.documentID, linkReach: reach, linkRole: linkRole,
                canCreateAccesses: shareCanInvite(abilities: pinRow?.abilities)))
        #if targetEnvironment(macCatalyst)
            _optionsPresentations = State(
                initialValue: OptionsPresentations(
                    client: viewModel.client, documentID: viewModel.documentID, serverOrigin: serverOrigin,
                    saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                    availability: viewModel.availability))
        #endif
        _pagesTreeViewModel = State(
            initialValue: PagesTreeViewModel(
                rootID: viewModel.documentID, client: viewModel.client, cache: childrenCache,
                saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                availability: viewModel.availability,
                // The drawer's root is this screen's document, so the editor's own gone state
                // is the signal its create guard needs.
                isParentUnavailable: { $0 == viewModel.documentID && viewModel.isUnavailable }))
    }

    /// What the drawer lists, and what arrived since a row's own count was fetched.
    private func hasServerSubpages(_ document: Document) -> Bool {
        pagesTreeViewModel.hasServerChildren(document) || viewModel.saveCoordinator.hasReceivedSubpages(document.id)
    }

    var body: some View {
        mainContent
            .pendingDeleteUndoAlert(for: heldForOutline($documentPendingUndo)) { document in
                viewModel.undoPendingDelete(document)
            }
            .deleteConfirmationAlert(
                for: heldForOutline($subpagePendingDeleteConfirmation),
                hasLocalSubpages: { viewModel.hasLocalSubpages($0) },
                hasServerSubpages: { hasServerSubpages($0) }
            ) { document in
                Task { await viewModel.deleteSubpage(document) }
            }
            .deleteConfirmationAlert(
                for: heldForOutline($drawerPendingDeleteConfirmation),
                hasLocalSubpages: { viewModel.hasLocalSubpages($0) },
                hasServerSubpages: { hasServerSubpages($0) }
            ) { document in
                Task {
                    await pagesTreeViewModel.deletePage(document)
                    // The drawer, which draws this error, has already closed.
                    if pagesTreeViewModel.errorKey == .options_error_delete {
                        toastMessage = ToastMessage(loc[.options_error_delete])
                    }
                }
            }
            .sheet(item: heldForOutline($documentPendingMove)) { document in
                MoveDocumentSheet(
                    client: viewModel.client, document: document,
                    saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
                    availability: viewModel.availability
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environment(loc)
            }
            .background(theme.colors.surfacePage)
            .toast($toastMessage, bottomInset: toastBottomInset)
            .documentRowPageActions(
                pageActions, saveCoordinator: viewModel.saveCoordinator, toastBottomInset: toastBottomInset,
                gate: heldForOutline
            ) { navigate(.open($0)) }
            .accessibilityHidden(presentsPagesTree)
            .modifier(pagesDrawerPresentation)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { shellToolbar }
            .onChange(of: reach) { _, reach in
                shareViewModel.adoptServerLink(reach: reach, role: shareViewModel.linkRole)
            }
            .onChange(of: linkRole) { _, linkRole in
                shareViewModel.adoptServerLink(reach: shareViewModel.linkReach, role: linkRole)
            }
            .onChange(of: nativeOpen.serverLink) { _, link in
                guard let link else { return }
                shareViewModel.adoptServerLink(reach: link.reach, role: link.role)
            }
            // The lists beside the page draw its link access too.
            .onChange(of: shareViewModel.linkReach) { _, _ in
                viewModel.saveCoordinator.announceListsOutdatedByLandedSave()
            }
            // Nil under this screen's own sheets, where a second presentation would be refused.
            .focusedSceneValue(\.documentActions, hasPendingPresentation ? nil : documentMenuActions)
            // The menu bar's other commands keep running off screen: a sheet, the Pages drawer or
            // a delete alert over a document must hold them as a window-level sheet does.
            .focusedSceneValue(\.documentPresentsOverPage, hasPendingPresentation)
            .onAppear {
                viewModel.noteEditorAppeared()
                viewModel.saveCoordinator.registerOpenEditor(viewModel.documentID, owner: viewModel) {
                    [weak viewModel, weak nativeOpen] in
                    guard let viewModel, let nativeOpen else { return }
                    Self.flushPendingSave(viewModel, nativeOpen)
                }
            }
            .onDisappear {
                viewModel.saveCoordinator.unregisterOpenEditor(viewModel.documentID, owner: viewModel)
            }
            .onChange(of: nativeSessionIdentity, initial: true) { _, _ in
                syncNativeEditingForCurrentRoute()
            }
            .onChange(of: canEditNative) { _, _ in
                syncNativeEditingForCurrentRoute()
            }
            .onChange(
                of: viewModel.saveCoordinator.hasMergedNotice(documentID: viewModel.documentID), initial: true
            ) { _, merged in
                guard merged else { return }
                viewModel.saveCoordinator.clearMergedNotice(documentID: viewModel.documentID)
                toastMessage = ToastMessage(loc[.editor_merged_notice])
                // An open page may not hold the other text yet; one still opening fetches it itself.
                if case .native = route { nativeOpen.refreshInBackground(viewModel: viewModel, isOffline: isOffline) }
            }
            .onChange(of: viewModel.availability.token) { _, _ in
                if viewModel.availability.isOffline {
                    isPresentingShareSheet = false
                    pendingShareAfterOptions = false
                }
            }
            .onChange(of: isOffline) { _, offline in
                if offline {
                    isPresentingShareSheet = false
                    pendingShareAfterOptions = false
                }
            }
            .sheet(isPresented: heldForOutline($isPresentingShareSheet)) { shareSheet.environment(loc) }
            .sheet(
                isPresented: heldForOutline($isPresentingOptionsSheet),
                onDismiss: {
                    if pendingShareAfterOptions && !isOffline {
                        pendingShareAfterOptions = false
                        isPresentingShareSheet = true
                    } else if pendingOutlineAfterOptions {
                        pendingOutlineAfterOptions = false
                        presentOutline(focusingFind: false)
                    } else if pendingFindAfterOptions {
                        pendingFindAfterOptions = false
                        presentOutline(focusingFind: true)
                    }
                }
            ) {
                optionsSheet.environment(loc)
            }
            .alert(
                loc[.native_editor_waiting_classic_discard_title],
                isPresented: heldForOutline($isConfirmingDiscardWaitingEdits)
            ) {
                Button(loc[.common_cancel], role: .cancel) {}
                Button(loc[.native_editor_recovery_discard], role: .destructive) {
                    Task {
                        await nativeOpen.discardWaitingClassicEdits(
                            viewModel: viewModel,
                            isOffline: isOffline,
                            canUpdate: pinRow?.abilities.update == true,
                            canMention: pinRow?.abilities.mention == true)
                    }
                }
            } message: {
                Text(loc[.native_editor_waiting_classic_discard_message])
            }
            .sheet(item: heldForOutline($conflictToResolve)) { conflict in
                ConflictSheetView(
                    conflict: conflict.value,
                    mergesText: viewModel.saveCoordinator.storedDraft(documentID: viewModel.documentID)?.replica
                        != nil,
                    onKeepMine: { nativeOpen.resolveConflictKeepingMine(viewModel: viewModel) },
                    onKeepServer: {
                        Task {
                            await nativeOpen.resolveConflictKeepingServer(
                                viewModel: viewModel,
                                isOffline: isOffline,
                                canUpdate: pinRow?.abilities.update == true,
                                canMention: pinRow?.abilities.mention == true)
                        }
                    }
                )
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .environment(loc)
            }
            .modifier(macOptionsPresentations)
    }

    private var nativeSaveFailed: Bool {
        guard !DocsPlatform.isMac, case .native(let session) = route, session.input != nil else { return false }
        return nativeSaveStatus(session) == .retry
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            EditorBannerStack(
                showsOfflineBanner: showsOfflineBanner,
                hasLocalCopy: viewModel.hasLocalCopy,
                limitedNativeOfflineRead: isWaitingClassicRoute || isOfflineCachedRoute,
                hasConflict: viewModel.visibleNativeSyncConflict != nil,
                saveFailed: nativeSaveFailed,
                saveFailureDetail: viewModel.saveFailureDetail,
                saveFailureOffersRetry: viewModel.saveFailureOffersRetry,
                onRetrySave: { nativeOpen.saveNow(viewModel: viewModel) },
                isDocumentPendingDelete: viewModel.isDocumentPendingDelete,
                canUndoPendingDelete: viewModel.canUndoPendingDeleteForThisDocument,
                errorKey: viewModel.errorKey,
                errorDetail: viewModel.errorDetail,
                onTapConflict: {
                    dismissFocusForConflictSheet()
                    conflictToResolve = viewModel.visibleNativeSyncConflict.map(IdentifiedSyncConflict.init)
                },
                onUndoPendingDelete: {
                    viewModel.undoPendingDeleteForThisDocument()
                    Task { await onReopenAfterUndo() }
                }
            )

            switch route {
            case .loading:
                EditorLoadingPlaceholder(title: viewModel.title, reach: shareViewModel.linkReach)
            case .native(let session):
                NativeEditorView(
                    session: session, title: viewModel.title, serverOrigin: serverOrigin,
                    saveStatus: session.input == nil ? nil : nativeSaveStatus(session),
                    saveFailureDetail: viewModel.saveFailureDetail,
                    saveFailureOffersRetry: viewModel.saveFailureOffersRetry,
                    onSave: { nativeOpen.saveNow(viewModel: viewModel) }, isOffline: isOffline,
                    documentID: viewModel.documentID,
                    uploadDocumentID: viewModel.isLocalDocument ? nil : viewModel.documentID,
                    mediaQueue: viewModel.saveCoordinator,
                    documentTitle: { [viewModel] id in viewModel.cachedDocumentTitle(for: id) },
                    documentTitleVersion: viewModel.documentTitleVersion,
                    resolveLinkedDocument: { [viewModel] id in await viewModel.openLinkedDocument(id) },
                    onOpenDocument: { navigate(.open($0)) },
                    inlinePickerSource: makeInlinePickerSource(),
                    showsStandaloneChrome: false,
                    headerContent: { AnyView(nativeHeader(session)) },
                    footerContent: { AnyView(nativeSubpagesFooter) },
                    externalOutlinePresented: $isPresentingOutline,
                    externalOutlineFocusesFind: $outlineFocusesFind,
                    externalHidesCompleted: $hidesCompleted,
                    outlineShortcutEnabled: !viewModel.isLoading && !hasPendingPresentation,
                    outlineClosesOutline: outlineGate.closesOutline(hasPendingRequest: hasPendingPresentation),
                    onOutlineAppear: { outlineGate.outlineAppeared() },
                    onOutlineDismiss: {
                        outlineGate.outlineDismissed()
                        if let held = outlineHeldNavigation.takeAfterOutlineDismissed() { perform(held) }
                    },
                    onScrollInteraction: { subpageSwipe = swipeRevealAfterScrollInteraction(subpageSwipe) },
                    externalIsEditing: effectiveNativeEditing,
                    // The title field is focused: the bar's marks would land on a body selection
                    // nobody is looking at.
                    formatsBody: !viewModel.isTitleFocused,
                    onRequestEdit: enterNativeEditing,
                    onExitEditing: exitNativeEditing
                )
            case .waitingClassicEdits:
                waitingClassicEditsContent
            case .preservedUnavailable:
                preservedUnavailableContent
            case .unavailable(let reason):
                unavailableContent(reason)
            case .readOnly(let reason):
                readOnlyContent(reason)
            }
        }
        .onChange(of: viewModel.availability.transportOfflineEvidence, initial: true) { _, raw in
            offlineBannerStatus.update(raw)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Copies the currently owned waiting classic draft (title + blank line + Markdown) to the
    /// pasteboard. Refuses when `waitingClassicContent` is nil (e.g. an unowned checkpointed create).
    @discardableResult
    func copyWaitingClassicPayload() -> Bool {
        guard let waiting = viewModel.waitingClassicContent else { return false }
        copyTextToPasteboard(waitingClassicCopyText(title: waiting.title, markdown: waiting.markdown))
        return true
    }

    private var waitingClassicEditsContent: some View {
        let waiting = viewModel.waitingClassicContent
        let noticeState = waitingClassicNoticeState(
            hasConflict: viewModel.visibleNativeSyncConflict != nil,
            isSyncing: nativeOpen.isWaitingClassicSyncing || viewModel.isWaitingClassicInFlight,
            isFailed: viewModel.isWaitingClassicFailed,
            isStalledOnline: !isOffline && !viewModel.availability.showsOfflineStatus && waiting != nil)

        return readOnlyContent(
            title: waiting?.title ?? viewModel.title,
            markdown: waiting?.markdown ?? "",
            note: nil
        ) {
            if noticeState != .hidden {
                WaitingClassicEditsNotice(
                    state: noticeState,
                    isUnsentPage: viewModel.isLocalDocument,
                    onRetry: {
                        Task { await nativeOpen.retryWaitingClassicEdits(viewModel: viewModel) }
                    },
                    onCopyText: {
                        if copyWaitingClassicPayload() {
                            toastMessage = ToastMessage(loc[.toast_text_copied])
                        }
                    },
                    onDiscard: {
                        isConfirmingDiscardWaitingEdits = true
                    })
            }
        }
    }

    /// The cached body of a page this route cannot edit: offline with no native replica, or
    /// waiting to be deleted. The banner stack carries the reason; only the offline case adds
    /// a note under the header.
    private func readOnlyContent(_ reason: NativeReadOnlyReason) -> some View {
        let cached = viewModel.contentCache.content(for: viewModel.documentID)
        return readOnlyContent(
            title: cached?.title ?? viewModel.title,
            markdown: cached?.markdown ?? "",
            note: reason == .offlineCached ? loc[.editor_offline_cached_read_only] : nil
        ) {
            EmptyView()
        }
    }

    /// The cached page's blocks. With the server's origin, a same-server attachment is a card that opens
    /// through the attachment loader (signed in, cached), not a plain link to Safari.
    nonisolated static func readOnlyBlocks(_ markdown: String, serverOrigin: String) -> [EditorBlock] {
        parseEditorBlocks(markdown, serverOrigin: serverOrigin)
    }

    private func readOnlyContent(
        title: String, markdown: String, note: String?, @ViewBuilder notice: () -> some View
    ) -> some View {
        let blocks = Self.readOnlyBlocks(markdown, serverOrigin: serverOrigin)
        let numbering = numberedIndices(in: blocks)
        return ScrollView {
            VStack(alignment: .leading, spacing: EditorBlockMetrics.blockSpacing) {
                VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
                    EditorDocumentHeader(
                        title: title, onEditTitle: nil, reach: shareViewModel.linkReach, peers: []
                    ) {
                        nativeHeaderStatus(session: nil)
                    }
                    if let note {
                        EditorNoticeLabel(
                            icon: .lock, title: note, foreground: theme.colors.textSecondary)
                    }
                    notice()
                }
                .padding(
                    .bottom,
                    EditorDocumentHeaderMetrics.headerToBodySpacing(mac: DocsPlatform.isMac)
                        - EditorBlockMetrics.blockSpacing)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                        let topSpacing: CGFloat =
                            index == 0
                            ? 0
                            : EditorBlockMetrics.interBlockSpacing(from: blocks[index - 1].kind, to: block.kind)
                        Group {
                            if case .image(let alt, let url) = block.kind,
                                let display = viewModel.pendingAttachmentDisplay(forPlaceholderURL: url)
                            {
                                PendingAttachmentImageView(
                                    alt: alt,
                                    display: display,
                                    showsActions: false,
                                    onRetry: {},
                                    onRemove: {}
                                )
                                .padding(.leading, EditorBlockMetrics.listIndentInset(block.indent))
                            } else {
                                MarkdownBlockView(
                                    block: block,
                                    serverOrigin: serverOrigin,
                                    numberedIndex: numbering[index],
                                    isOffline: isOffline,
                                    onToggleChecklist: nil,
                                    onTapText: nil
                                )
                            }
                        }
                        .padding(.top, topSpacing)
                    }
                }
                .textSelection(.enabled)

                subpagesSection
                    .padding(
                        .top,
                        EditorDocumentHeaderMetrics.headerToBodySpacing(mac: DocsPlatform.isMac)
                            - EditorBlockMetrics.blockSpacing)
            }
            .padding(.horizontal, EditorBlockMetrics.gutter)
            .padding(.top, EditorDocumentHeaderMetrics.topPadding(mac: DocsPlatform.isMac))
            .padding(.bottom, DocsSpacing.spaceLG)
            .frame(maxWidth: .infinity, alignment: .leading)
            .readingColumn()
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting {
                subpageSwipe = swipeRevealAfterScrollInteraction(subpageSwipe)
            }
        }
    }

    private var preservedUnavailableContent: some View {
        unavailableContent(
            title: loc[.native_editor_owned_unavailable_title],
            body: loc[.native_editor_owned_unavailable_body],
            icon: .description,
            retry: nil)
    }

    /// The native surface's own error/empty state: a failed fetch, an unreadable
    /// fetched state, a failed seed, a page never opened on this device, or one the
    /// server no longer serves.
    @ViewBuilder
    private func unavailableContent(_ reason: NativeOpenUnavailable) -> some View {
        let copy: (title: L10nKey, body: L10nKey, icon: MaterialIcon)? =
            switch reason {
            case .openFailed: (.native_editor_open_failed_title, .native_editor_open_failed_body, .error)
            case .unreadableState: (.native_editor_unreadable_title, .native_editor_unreadable_body, .warning)
            case .seedFailed: (.native_editor_seed_failed_title, .native_editor_seed_failed_body, .warning)
            case .offlineNeverOpened:
                (.native_editor_offline_never_opened_title, .native_editor_offline_never_opened_body, .wifi_off)
            case .noLongerAvailable: nil
            }
        // A page never opened has nothing to retry until the device is back online.
        let offersRetry = reason != .offlineNeverOpened || !showsOfflineStatus
        if let copy {
            unavailableContent(
                title: loc[copy.title],
                body: loc[copy.body],
                icon: copy.icon,
                retry: offersRetry
                    ? {
                        Task {
                            await nativeOpen.retry(
                                viewModel: viewModel, isOffline: isOffline,
                                canUpdate: pinRow?.abilities.update == true,
                                canMention: pinRow?.abilities.mention == true)
                        }
                    }
                    : nil)
        } else {
            // As the classic editor showed it: the banner says so over an empty page, nothing to retry.
            readOnlyContent(title: viewModel.title, markdown: "", note: nil) { EmptyView() }
        }
    }

    private func unavailableContent(
        title: String, body: String, icon: MaterialIcon, retry: (() -> Void)?
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: EditorBlockMetrics.blockSpacing) {
                EditorDocumentHeader(
                    title: viewModel.title, onEditTitle: nil, reach: shareViewModel.linkReach, peers: []
                ) {
                    nativeHeaderStatus(session: nil)
                }
                .padding(
                    .bottom,
                    EditorDocumentHeaderMetrics.headerToBodySpacing(mac: DocsPlatform.isMac)
                        - EditorBlockMetrics.blockSpacing)

                ContentUnavailableView {
                    Label {
                        Text(title)
                    } icon: {
                        MaterialSymbol(icon, size: 44)
                    }
                } description: {
                    Text(body)
                } actions: {
                    if let retry {
                        DocsButton(title: loc[.common_retry], variant: .secondary, action: retry)
                    }
                }
                .frame(maxWidth: .infinity)

                subpagesSection
                    .padding(
                        .top,
                        EditorDocumentHeaderMetrics.headerToBodySpacing(mac: DocsPlatform.isMac)
                            - EditorBlockMetrics.blockSpacing)
            }
            .padding(.horizontal, EditorBlockMetrics.gutter)
            .padding(.top, EditorDocumentHeaderMetrics.topPadding(mac: DocsPlatform.isMac))
            .padding(.bottom, DocsSpacing.spaceLG)
            .frame(maxWidth: .infinity, alignment: .leading)
            .readingColumn()
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting {
                subpageSwipe = swipeRevealAfterScrollInteraction(subpageSwipe)
            }
        }
    }

    private func nativeHeader(_ session: NativeEditorSession) -> some View {
        let rawPeers = session.awareness?.peers ?? []
        let peers = presentedPeerCount(peerCount: rawPeers.count, isOffline: isOffline) == nil ? [] : rawPeers
        // The header's reach control opens the same sheet as the toolbar's Share, and is
        // offered under the same rule (no local document, not offline).
        let canShare = editorToolbarActions(
            isEditing: effectiveNativeEditing, isLocal: viewModel.isLocalDocument, isOffline: isOffline
        ).contains(.share)
        return VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
            EditorDocumentHeader(
                title: viewModel.title,
                onEditTitle: effectiveNativeEditing
                    ? { nativeOpen.updateTitle($0, viewModel: viewModel) }
                    : nil,
                currentTitle: { viewModel.title },
                reach: shareViewModel.linkReach,
                peers: peers,
                onOpenShare: canShare ? { isPresentingShareSheet = true } : nil,
                onConsumeInitialTitleFocus: {
                    viewModel.consumeNativeInitialTitleFocus(
                        isEditing: effectiveNativeEditing, canEdit: canEditNative)
                },
                onTitleFocusChange: { viewModel.isTitleFocused = $0 },
                onTitleReturn: { session.requestBodyFocusWhenReady() }
            ) {
                nativeHeaderStatus(session: session)
            }
            if let reason = editUnavailableReason(for: session) {
                NativeEditUnavailableNotice(reason: reason)
            }
        }
        .padding(.horizontal, EditorBlockMetrics.gutter)
        .padding(.top, EditorDocumentHeaderMetrics.topPadding(mac: DocsPlatform.isMac))
        .padding(.bottom, DocsSpacing.spaceXS)
    }

    /// Nothing about subpages while the page is being written.
    @ViewBuilder private var nativeSubpagesFooter: some View {
        if !effectiveNativeEditing {
            subpagesSection
                .padding(.horizontal, EditorBlockMetrics.gutter)
                .padding(.bottom, DocsSpacing.spaceLG)
        }
    }

    /// Whether a sub-page may be filed under the open page — the server's `childrenCreate` for
    /// it, denied where the row is missing, and always allowed under a page that exists only on
    /// this device. See `nativeOffersAddChild`.
    private var canCreateChild: Bool {
        viewModel.isLocalDocument || (pinRow?.abilities.childrenCreate ?? false)
    }

    private var subpagesSection: some View {
        EditorSubpagesSection(
            viewModel: viewModel,
            showsAddSubpage: nativeOffersAddChild(
                route: route, isUnavailable: viewModel.isUnavailable, canCreateChild: canCreateChild),
            subpageSwipe: $subpageSwipe,
            documentPendingUndo: $documentPendingUndo,
            subpagePendingDeleteConfirmation: $subpagePendingDeleteConfirmation,
            documentPendingMove: $documentPendingMove,
            pageActions: { pageActionsMenu($0) },
            onNavigate: navigate)
    }

    @ViewBuilder
    private func nativeHeaderStatus(session: NativeEditorSession?) -> some View {
        let hasUnsaved = viewModel.isNativeLocalContentUnsaved(
            sessionHasPendingSave: session?.hasPendingSave ?? false)
        // The Mac's quiet line is `textSecondary`; the phone keeps the caption's own tones.
        let passiveColor = DocsPlatform.isMac ? theme.colors.textSecondary : nil
        if let session, session.input != nil {
            let display = nativeSaveStatus(session)
            if display == .none {
                EditorSyncCaptionLabel(
                    hasUnsavedLocalContent: hasUnsaved,
                    hasConflict: viewModel.visibleNativeSyncConflict != nil,
                    showsOfflineStatus: showsOfflineStatus,
                    controlsOffline: isOffline,
                    saveState: viewModel.saveState,
                    lastSyncedAt: viewModel.lastSyncedAt,
                    passiveColor: passiveColor,
                    onRetry: { nativeOpen.saveNow(viewModel: viewModel) })
            } else if !nativeSaveFailed {  // which is pinned above the page
                SaveStatusIndicator(
                    display: display, failureDetail: viewModel.saveFailureDetail,
                    failureOffersRetry: viewModel.saveFailureOffersRetry,
                    minHeight: DocsSpacing.controlHeight,
                    passiveColor: passiveColor,
                    onTap: { nativeOpen.saveNow(viewModel: viewModel) })
            }
        } else {
            EditorSyncCaptionLabel(
                hasUnsavedLocalContent: isWaitingClassicRoute ? viewModel.hasWaitingClassicWork : hasUnsaved,
                hasConflict: viewModel.visibleNativeSyncConflict != nil,
                showsOfflineStatus: showsOfflineStatus,
                controlsOffline: isOffline,
                saveState: viewModel.saveState,
                lastSyncedAt: viewModel.lastSyncedAt,
                passiveColor: passiveColor,
                onRetry: {
                    if isWaitingClassicRoute {
                        Task { await nativeOpen.retryWaitingClassicEdits(viewModel: viewModel) }
                    } else {
                        nativeOpen.saveNow(viewModel: viewModel)
                    }
                })
        }
    }

    @ToolbarContentBuilder
    private var shellToolbar: some ToolbarContent {
        // The Mac sidebar already lists the pages tree; its button is for the collapsed sidebar.
        if macShowsPagesTreeButton(isMac: DocsPlatform.isMac, sidebarVisible: sidebarVisible) {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    isPresentingPagesTree = true
                } label: {
                    ToolbarIcon(.account_tree)
                }
                .buttonBorderShape(.circle)
                .accessibilityLabel(loc[.pages_open])
                .accessibilityInputLabels([loc[.pages_open]])
                .help(loc[.pages_open])
                .accessibilityHidden(presentsPagesTree)
                .toolbarIconTint()
            }
            .macTitleBarItem()
        }
        #if targetEnvironment(macCatalyst)
            ToolbarItem(placement: .topBarLeading) {
                MacTitleBarTitle(
                    title: viewModel.title,
                    status: titleBarStatus,
                    hasUnsavedLocalContent: titleBarHasUnsavedLocalContent,
                    hasConflict: viewModel.visibleNativeSyncConflict != nil,
                    showsOfflineStatus: showsOfflineStatus,
                    controlsOffline: isOffline,
                    saveState: viewModel.saveState,
                    lastSyncedAt: viewModel.lastSyncedAt)
            }
            .macTitleBarItem()
            // One item for all three: the Mac rebuilds its toolbar when items come and go, and left
            // an empty stretched capsule where Share had been.
            ToolbarItem(placement: .topBarTrailing) {
                MacTitleBarHost {
                    HStack(spacing: DocsSpacing.spaceXS) {
                        editButton
                        if offersShare { shareButton }
                        optionsMenu
                    }
                }
            }
            .macTitleBarItem()
        #else
            // Just before Done: the pair a regular-width iPad moves up out of the formatting bar.
            if historyInToolbar, case .native(let session) = route, let input = session.input {
                ToolbarItem(placement: .topBarTrailing) {
                    NativeHistoryToolbarPair(input: input, loc: loc)
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            ToolbarItem(placement: .topBarTrailing) { editButton }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            if offersShare {
                ToolbarItem(placement: .topBarTrailing) { shareButton }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isPresentingOptionsSheet = true
                } label: {
                    ToolbarIcon(.more_horiz)
                }
                .buttonBorderShape(.circle)
                .accessibilityLabel(loc[.editor_action_options])
                .accessibilityInputLabels([loc[.editor_action_options]])
                .help(loc[.editor_action_options])
                .accessibilityHidden(presentsPagesTree)
                .toolbarIconTint()
            }
        #endif
    }

    /// Undo and Redo sit in the navigation bar on a regular-width iPad, and in the bar elsewhere
    /// (see `nativeHistorySurfaces`); only while the document is being edited.
    private var historyInToolbar: Bool {
        effectiveNativeEditing
            && nativeHistorySurfaces(isMac: DocsPlatform.isMac, sizeClass: horizontalSizeClass).toolbar
    }

    private var offersShare: Bool {
        editorToolbarActions(
            isEditing: effectiveNativeEditing, isLocal: viewModel.isLocalDocument, isOffline: isOffline
        ).contains(.share)
    }

    private var editButton: some View {
        let editing = effectiveNativeEditing
        return Button {
            if editing { exitNativeEditing() } else { enterNativeEditing() }
        } label: {
            ToolbarIcon(editing ? .check : .edit, filled: editing)
        }
        .disabled(!editing && !canEditNative)
        .buttonBorderShape(.circle)
        .accessibilityLabel(loc[editing ? .editor_action_done : .editor_action_edit])
        .accessibilityInputLabels([loc[editing ? .editor_action_done : .editor_action_edit]])
        .help(loc[editing ? .editor_action_done : .editor_action_edit])
        .accessibilityHidden(presentsPagesTree)
        .toolbarIconTint(isSelected: editing)
    }

    private var shareButton: some View {
        Button {
            guard !isOffline else { return }
            isPresentingShareSheet = true
        } label: {
            ToolbarIcon(.share)
        }
        .buttonBorderShape(.circle)
        .accessibilityLabel(loc[.editor_action_share])
        .accessibilityInputLabels([loc[.editor_action_share]])
        .help(loc[.editor_action_share])
        .accessibilityHidden(presentsPagesTree)
        .toolbarIconTint()
    }

    /// The status the header shows while editing; `.none` leaves both on the sync caption.
    private var titleBarStatus: SaveStatusDisplay {
        guard case .native(let session) = route, session.input != nil else { return .none }
        return nativeSaveStatus(session)
    }

    /// The title bar's sync line, from the same caption the header uses.
    private var titleBarHasUnsavedLocalContent: Bool {
        if case .native(let session) = route {
            return viewModel.isNativeLocalContentUnsaved(sessionHasPendingSave: session.hasPendingSave)
        }
        return isWaitingClassicRoute
            ? viewModel.hasWaitingClassicWork
            : viewModel.isNativeLocalContentUnsaved(sessionHasPendingSave: false)
    }

    #if targetEnvironment(macCatalyst)
        /// The Mac "…" is a pull-down menu rather than the Options sheet, with the same rows and
        /// the same availability rules — both come from `optionsActions`.
        private var optionsMenu: some View {
            Menu {
                ForEach(
                    optionsActions(
                        isLocalDocument: optionsViewModel.isLocalDocument,
                        isOffline: isOffline,
                        canOpenOutline: canOpenOutline,
                        canShare: true,
                        abilities: optionsViewModel.abilities,
                        offersHideCompleted: offersHideCompleted),
                    id: \.kind
                ) { action in
                    menuItem(for: action)
                }
            } label: {
                ToolbarIcon(.more_horiz)
            }
            .menuIndicator(.hidden)
            .menuStyle(.button)
            .accessibilityLabel(loc[.editor_action_options])
            .accessibilityInputLabels([loc[.editor_action_options]])
            .help(loc[.editor_action_options])
            .accessibilityHidden(presentsPagesTree)
            .toolbarIconTint()
        }

        @ViewBuilder
        private func menuItem(for action: OptionsAction) -> some View {
            switch action.kind {
            case .outline:
                Button {
                    presentOutline(focusingFind: false)
                } label: {
                    Label {
                        Text(loc[.outline_title])
                    } icon: {
                        MaterialIcon.subject.templateImage(pointSize: 16)
                    }
                }
            case .findInPage:
                Button {
                    presentOutline(focusingFind: true)
                } label: {
                    Label {
                        Text(loc[.outline_find_placeholder])
                    } icon: {
                        MaterialIcon.search.templateImage(pointSize: 16)
                    }
                }
            case .hideCompleted:
                Button {
                    hidesCompleted.toggle()
                } label: {
                    Label {
                        Text(
                            loc[
                                hidesCompleted
                                    ? .editor_checklist_show_completed : .editor_checklist_hide_completed])
                    } icon: {
                        MaterialIcon.checklist.templateImage(pointSize: 16)
                    }
                }
            case .pin:
                Button {
                    runDocumentAction(.pin)
                } label: {
                    Label {
                        Text(optionsViewModel.isFavorite ? loc[.options_unpin] : loc[.options_pin])
                    } icon: {
                        MaterialIcon.push_pin.templateImage(pointSize: 16, fill: optionsViewModel.isFavorite)
                    }
                }
            case .copyLink:
                Button {
                    copyDocumentLink()
                } label: {
                    Label {
                        Text(loc[.options_copy_link])
                    } icon: {
                        MaterialIcon.link.templateImage(pointSize: 16)
                    }
                }
            case .shareLink:
                if let url = documentShareURL(serverOrigin: serverOrigin, documentID: viewModel.documentID) {
                    ShareLink(item: url) {
                        Label {
                            Text(loc[.options_share_link])
                        } icon: {
                            MaterialIcon.share.templateImage(pointSize: 16)
                        }
                    }
                }
            case .share:
                Button {
                    runDocumentAction(.share)
                } label: {
                    Label {
                        Text(loc[.options_share])
                    } icon: {
                        MaterialIcon.group.templateImage(pointSize: 16)
                    }
                }
            case .versionHistory:
                Button {
                    optionsPresentations.isPresentingVersionHistory = true
                } label: {
                    Label {
                        Text(loc[.versions_title])
                    } icon: {
                        MaterialIcon.history.templateImage(pointSize: 16)
                    }
                }
                .disabled(!action.isEnabled)
            case .move:
                Button {
                    runDocumentAction(.move)
                } label: {
                    Label {
                        Text(loc[.options_move])
                    } icon: {
                        MaterialIcon.account_tree.templateImage(pointSize: 16)
                    }
                }
                .disabled(!action.isEnabled)
            case .duplicate:
                Button {
                    runDocumentAction(.duplicate)
                } label: {
                    Label {
                        Text(loc[.options_duplicate])
                    } icon: {
                        MaterialIcon.content_copy.templateImage(pointSize: 16)
                    }
                }
                .disabled(!action.isEnabled || optionsViewModel.isDuplicating)
            case .delete:
                Divider()
                Button(role: .destructive) {
                    runDocumentAction(.delete)
                } label: {
                    Label {
                        Text(loc[.options_delete_document])
                    } icon: {
                        MaterialIcon.delete.templateImage(pointSize: 16)
                    }
                }
            }
        }

        /// A page with sub-pages asks which of them to take; one without them is copied on the tap.
        private func requestDuplicate() {
            guard !optionsViewModel.isDuplicating else { return }
            if optionsViewModel.asksAboutSubpages {
                optionsPresentations.isConfirmingDuplicate = true
                return
            }
            Task {
                await optionsViewModel.duplicate(withDescendants: false, isOffline: isOffline)
                if let copy = optionsViewModel.duplicatedDocument {
                    openCopy(copy)
                } else if let errorKey = optionsViewModel.errorKey {
                    toastMessage = ToastMessage(loc[errorKey])
                }
            }
        }

        /// The one implementation of each document action, run by this menu and by the File menu.
        private func runDocumentAction(_ kind: OptionsAction.Kind) {
            switch kind {
            case .pin:
                Task {
                    await optionsViewModel.toggleFavorite(isOffline: isOffline)
                    if let errorKey = optionsViewModel.errorKey {
                        toastMessage = ToastMessage(loc[errorKey])
                    }
                }
            case .share: isPresentingShareSheet = true
            case .move: optionsPresentations.isPresentingMove = true
            case .duplicate: requestDuplicate()
            case .delete: optionsPresentations.isConfirmingDelete = true
            // Not document actions: these keep their own surfaces.
            case .outline, .findInPage, .hideCompleted, .copyLink, .shareLink, .versionHistory: break
            }
        }
    #endif

    private var macOptionsPresentations: some ViewModifier {
        #if targetEnvironment(macCatalyst)
            OptionsPresentationsModifier(
                presentations: optionsPresentations,
                viewModel: optionsViewModel,
                availability: viewModel.availability,
                onDeleted: handleOptionsDeleted,
                title: viewModel.title,
                onRestored: showRestoredVersion,
                onDuplicated: openCopy,
                onError: { errorKey in toastMessage = ToastMessage(loc[errorKey]) },
                gate: heldForOutline)
        #else
            EmptyModifier()
        #endif
    }

    /// The server's copy opens for reading, like any other page: not the create path, which puts
    /// a fresh page into typing mode.
    private func openCopy(_ document: Document) {
        viewModel.saveCoordinator.announceListsOutdatedByLandedSave()
        navigate(.open(document))
    }

    /// The server has undone the later edits: read the page again, and its row in every list.
    private func showRestoredVersion(undo: @escaping UndoRestore) {
        readPageAgain()
        toastMessage = undoToast(.versions_restored, undo: undo)
    }

    private func readPageAgain() {
        nativeOpen.showRestoredVersion(viewModel: viewModel, isOffline: isOffline)
        viewModel.saveCoordinator.announceListsOutdatedByLandedSave()
    }

    private func undoToast(_ key: L10nKey, undo: @escaping UndoRestore) -> ToastMessage {
        // Longer than other toasts: the sheets are still closing over its first seconds, and this is
        // the only way back to text too new to have a version of its own.
        ToastMessage(loc[key], actionLabel: loc[.editor_format_undo], duration: .seconds(10)) {
            // Gone at once, so one restore is never undone twice.
            toastMessage = nil
            Task {
                let isUndone = await undo()
                // Also after a failure: the server may have undone it and only its answer was lost.
                readPageAgain()
                toastMessage =
                    isUndone
                    ? ToastMessage(loc[.versions_restore_undone])
                    : undoToast(.versions_error_undo_restore, undo: undo)
            }
        }
    }

    private func handleOptionsDeleted(_ queued: Bool) {
        if queued {
            viewModel.handleDidQueueDelete()
        } else {
            viewModel.noteDeletedFromThisScreen()
        }
        onDeleted?()
    }

    private func copyDocumentLink() {
        if let url = documentShareURL(serverOrigin: serverOrigin, documentID: viewModel.documentID) {
            UIPasteboard.general.string = url.absoluteString
            toastMessage = ToastMessage(loc[.toast_link_copied])
        }
    }

    private var shareSheet: some View {
        ShareSheetView(
            viewModel: shareViewModel,
            shareURL: documentShareURL(serverOrigin: serverOrigin, documentID: viewModel.documentID),
            currentUserID: viewModel.signedInUserID,
            onLinkCopied: { toastMessage = ToastMessage(loc[.toast_link_copied]) },
            // This account removed its own access, so the page is as good as deleted: the same
            // exit a deletion from the Options sheet takes. One a link still opens keeps what is
            // cached, but this screen's rights are the old ones, so it closes all the same.
            onAccessLost: { pageIsStillReadable in
                if pageIsStillReadable {
                    viewModel.saveCoordinator.announceListsOutdatedByLandedSave()
                } else {
                    viewModel.saveCoordinator.completeImmediateDelete(documentID: viewModel.documentID)
                }
                handleOptionsDeleted(false)
            },
            // The server's answer decides what this account may do here: managing existing members
            // and invitations reads `accessesManage`, inviting new members reads `accessesCreate`
            // (refreshed by `shareViewModel.load()`), link reach needs `linkConfiguration`, and
            // Owner may only be granted by an owner.
            canManageAccesses: pinRow?.abilities.accessesManage == true,
            canConfigureLink: shareCanConfigureLink(abilities: pinRow?.abilities),
            canGrantOwner: pinRow?.userRole == .owner
        )
        .modifier(ShareSheetPresentation())
    }

    private var optionsSheet: some View {
        OptionsSheetView(
            viewModel: optionsViewModel,
            client: viewModel.client,
            documentID: viewModel.documentID,
            serverOrigin: serverOrigin,
            shareURL: documentShareURL(serverOrigin: serverOrigin, documentID: viewModel.documentID),
            saveCoordinator: viewModel.saveCoordinator,
            signedInUser: viewModel.signedInUser,
            availability: viewModel.availability,
            onLinkCopied: { toastMessage = ToastMessage(loc[.toast_link_copied]) },
            onDuplicated: openCopy,
            title: viewModel.title,
            onVersionRestored: showRestoredVersion,
            onShare: { pendingShareAfterOptions = true },
            onOutline: canOpenOutline ? { pendingOutlineAfterOptions = true } : nil,
            onFind: canOpenOutline ? { pendingFindAfterOptions = true } : nil,
            hidesCompleted: offersHideCompleted ? $hidesCompleted : nil,
            onDeleted: handleOptionsDeleted
        )
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private static func flushPendingSave(_ viewModel: EditorViewModel, _ nativeOpen: NativeEditorOpen) {
        if viewModel.hasPendingNativeTitleEdit { nativeOpen.scheduleTitleSave() }
        nativeOpen.flushPendingSave()
    }

    private var hasPendingPresentation: Bool {
        let base =
            isPresentingShareSheet || isPresentingOptionsSheet || isPresentingPagesTree
            || documentPendingMove != nil || subpagePendingDeleteConfirmation != nil
            || drawerPendingDeleteConfirmation != nil || documentPendingUndo != nil || conflictToResolve != nil
            || isConfirmingDiscardWaitingEdits || outlineHeldNavigation.isHolding
            || pageActions.awaitingAnswer != nil
        #if targetEnvironment(macCatalyst)
            return base || optionsPresentations.isPresentingVersionHistory || optionsPresentations.isPresentingMove
                || optionsPresentations.isConfirmingDelete || optionsPresentations.isConfirmingDuplicate
        #else
            return base
        #endif
    }

    private func heldForOutline(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { outlineGate.releases(binding.wrappedValue) }, set: { binding.wrappedValue = $0 })
    }

    private func heldForOutline<Item>(_ binding: Binding<Item?>) -> Binding<Item?> {
        Binding(get: { outlineGate.release(binding.wrappedValue) }, set: { binding.wrappedValue = $0 })
    }

    private var presentsPagesTree: Bool { outlineGate.releases(isPresentingPagesTree) }

    private var pagesDrawerPresentation: some ViewModifier {
        PagesDrawerPresentation(
            isPresented: Binding(get: { presentsPagesTree }, set: { isPresentingPagesTree = $0 }),
            isGestureEnabled: !hasPendingPresentation && !isPresentingOutline,
            onPresentedByDrag: { AccessibilityNotification.ScreenChanged().post() }
        ) { progress, pan in
            pagesTreeDrawer(progress: progress, pan: pan)
        }
    }

    private func pagesTreeDrawer(progress: CGFloat, pan: PagesDrawerPanHandlers) -> some View {
        PagesTreeDrawer(
            viewModel: pagesTreeViewModel,
            rootTitle: viewModel.title.isEmpty ? loc[.common_untitled] : viewModel.title,
            showsNewPage: nativeOffersAddChild(
                route: route, isUnavailable: viewModel.isUnavailable, canCreateChild: canCreateChild),
            onOpen: { document in
                guard !viewModel.isDeletePending(document) else {
                    isPresentingPagesTree = false
                    documentPendingUndo = document
                    return
                }
                isPresentingPagesTree = false
                navigate(.open(document))
            },
            onCreated: { document in
                dismissPagesTree()
                navigate(.created(document))
            },
            onClose: { dismissPagesTree() },
            onRequestDelete: { document in
                dismissPagesTree()
                drawerPendingDeleteConfirmation = document
            },
            onRequestMove: { document in
                dismissPagesTree()
                documentPendingMove = document
            },
            pageActions: { document in
                pageActionsMenu(document).map { action in
                    SwipeRevealAction(id: action.id, icon: action.icon, label: action.label, isMenuOnly: true) {
                        dismissPagesTree()
                        action.handler()
                    }
                }
            },
            onUndoPendingDelete: { document in
                dismissPagesTree()
                documentPendingUndo = document
            },
            progress: progress,
            pan: pan
        )
        .task {
            if presentsPagesTree { AccessibilityNotification.ScreenChanged().post() }
            guard !viewModel.isDocumentPendingDelete else { return }
            await pagesTreeViewModel.loadRoot()
        }
    }

    private func pageActionsMenu(_ document: Document) -> [SwipeRevealAction] {
        pageActions.menu(
            for: document, client: viewModel.client, serverOrigin: serverOrigin,
            saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
            availability: viewModel.availability,
            hasServerSubpages: hasServerSubpages(document),
            loc: loc)
    }

    private func dismissPagesTree() {
        isPresentingPagesTree = false
        AccessibilityNotification.ScreenChanged().post()
    }

    private func navigate(_ navigation: EditorNavigation) {
        isPresentingOutline = false
        if let now = outlineHeldNavigation.request(navigation, isOutlineOnScreen: outlineGate.isOutlineOnScreen) {
            perform(now)
        }
    }

    private func perform(_ navigation: EditorNavigation) {
        switch navigation {
        case .open(let document): onOpenDocument?(document)
        case .created(let document): onCreatedDocument?(document)
        }
    }

    private func presentOutline(focusingFind: Bool) {
        if isPresentingPagesTree { dismissPagesTree() }
        outlineFocusesFind = focusingFind
        isPresentingOutline = true
    }

    private func dismissFocusForConflictSheet() {
        if case .native(let session) = route {
            session.textView.resignFirstResponder()
        }
    }

    private func enterNativeEditing() {
        guard canEditNative else { return }
        if case .native(let session) = route {
            session.setEditing(true)
            // On the Mac, Edit puts the caret in the text so typing starts at once.
            if DocsPlatform.isMac { session.requestBodyFocusWhenReady() }
        }
        isNativeEditing = true
    }

    private func exitNativeEditing() {
        if case .native(let session) = route {
            session.setEditing(false)
        }
        isNativeEditing = false
        viewModel.clearNativeInitialTitleFocus()
    }

    private func syncNativeEditingForCurrentRoute() {
        guard canEditNative else {
            isNativeEditing = false
            viewModel.clearNativeInitialTitleFocus()
            return
        }
        if viewModel.consumeNativeNewDocumentEntryIfNeeded(canEdit: canEditNative) {
            if case .native(let session) = route {
                session.setEditing(true)
            }
            isNativeEditing = true
        } else {
            isNativeEditing = false
        }
    }

    private func nativeSaveStatus(_ session: NativeEditorSession) -> SaveStatusDisplay {
        nativeSaveStatusDisplay(
            hasUnsentEdits: session.hasPendingSave || viewModel.hasPendingNativeTitleEdit,
            saveState: viewModel.saveState, hasConflict: viewModel.visibleNativeSyncConflict != nil,
            hasUnsavedLocalContent: viewModel.isNativeLocalContentUnsaved(
                sessionHasPendingSave: session.hasPendingSave),
            connectionDown: isOffline || viewModel.availability.connectionAppearsDown)
    }
}

/// Explains beneath `EditorDocumentHeader` why native editing is unavailable.
private struct NativeEditUnavailableNotice: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc

    let reason: NativeEditUnavailableReason

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
            MaterialSymbol(reason.icon, size: 15, relativeTo: .footnote)
            VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                Text(reason.localizedNote(using: loc))
                    .font(DocsFont.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                if let details = reason.localizedDetailsLine(using: loc) {
                    Text(details)
                        .font(DocsFont.caption)
                        .foregroundStyle(theme.colors.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .foregroundStyle(theme.colors.textSecondary)
        .padding(.horizontal, DocsSpacing.spaceSM)
        .padding(.vertical, DocsSpacing.spaceXS)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.colors.gray050, in: RoundedRectangle(cornerRadius: DocsRadius.lg))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("nativeEditor.editUnavailableNotice")
        .announcedToVoiceOver(reason.localizedNote(using: loc))
    }
}

/// Pure display state for the notice card shown below the header on `.waitingClassicEdits`.
enum WaitingClassicNoticeState: Equatable, Sendable {
    case waitingOffline
    case syncing
    case failed
    case hidden

    /// The recovery buttons the card shows: only a refused draft offers any. An unsent page
    /// offers no Discard: it stays on the device until it uploads.
    func actions(isUnsentPage: Bool) -> [WaitingClassicNoticeAction] {
        guard self == .failed else { return [] }
        return isUnsentPage ? [.retry, .copyText] : [.retry, .copyText, .discard]
    }
}

enum WaitingClassicNoticeAction: Equatable, Sendable {
    case retry, copyText, discard
}

/// Maps coordinator/route flags to the waiting-classic notice card state.
/// Conflicts surface through the existing red conflict pill + `ConflictSheetView`.
/// `isStalledOnline`: online, with this account's edits still waiting after the last pass. A
/// transient refusal (a 401, a proxy's HTML 404) leaves the draft deferred rather than failed,
/// and "Waiting to sync your offline edits" with no buttons would be untrue online, so the card
/// offers Couldn't sync's Retry / Copy text / Discard without marking the draft failed.
func waitingClassicNoticeState(
    hasConflict: Bool,
    isSyncing: Bool,
    isFailed: Bool,
    isStalledOnline: Bool = false
) -> WaitingClassicNoticeState {
    if hasConflict { return .hidden }
    if isSyncing { return .syncing }
    if isFailed || isStalledOnline { return .failed }
    return .waitingOffline
}

/// Builds the copyable plain-text payload for waiting classic edits: title, a blank line,
/// and the body Markdown (omitting the blank-line separator when either half is empty).
func waitingClassicCopyText(title: String, markdown: String) -> String {
    switch (title.isEmpty, markdown.isEmpty) {
    case (false, false): return "\(title)\n\n\(markdown)"
    case (false, true): return title
    case (true, false): return markdown
    case (true, true): return ""
    }
}

/// Grey notice card under `EditorDocumentHeader` for the `.waitingClassicEdits` route,
/// matching `NativeEditUnavailableNotice`'s surface and spacing.
struct WaitingClassicEditsNotice: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc

    let state: WaitingClassicNoticeState
    var isUnsentPage = false
    let onRetry: () -> Void
    let onCopyText: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        switch state {
        case .waitingOffline:
            noticeCard(accessibilityChildren: .combine) {
                HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                    MaterialSymbol(.sync, size: 15, relativeTo: .footnote)
                    Text(loc[.native_editor_waiting_classic_offline])
                        .font(DocsFont.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(theme.colors.textSecondary)
            }
            .announcedToVoiceOver(loc[.native_editor_waiting_classic_offline])
        case .syncing:
            noticeCard(accessibilityChildren: .combine) {
                HStack(alignment: .center, spacing: DocsSpacing.spaceXS) {
                    ProgressView()
                        .controlSize(.small)
                    Text(loc[.native_editor_waiting_classic_syncing])
                        .font(DocsFont.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(theme.colors.textSecondary)
            }
            .announcedToVoiceOver(loc[.native_editor_waiting_classic_syncing])
        case .failed:
            noticeCard(accessibilityChildren: .contain) {
                VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
                    HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                        MaterialSymbol(.error, size: 15, relativeTo: .footnote)
                            .foregroundStyle(theme.colors.danger)
                        Text(loc[.native_editor_waiting_classic_failed])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: DocsSpacing.spaceXS) {
                            failedActionButtons
                        }
                        VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
                            failedActionButtons
                        }
                    }
                }
            }
            .announcedToVoiceOver(loc[.native_editor_waiting_classic_failed])
        case .hidden:
            EmptyView()
        }
    }

    private func noticeCard<Content: View>(
        accessibilityChildren: AccessibilityChildBehavior,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, DocsSpacing.spaceSM)
            .padding(.vertical, DocsSpacing.spaceXS)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.colors.gray050, in: RoundedRectangle(cornerRadius: DocsRadius.lg))
            .accessibilityElement(children: accessibilityChildren)
            .accessibilityIdentifier("nativeEditor.waitingClassicNotice")
    }

    @ViewBuilder
    private var failedActionButtons: some View {
        ForEach(state.actions(isUnsentPage: isUnsentPage), id: \.self) { action in
            button(for: action)
        }
    }

    /// The handler each recovery button runs; the view and its tests share it.
    func perform(_ action: WaitingClassicNoticeAction) {
        switch action {
        case .retry: onRetry()
        case .copyText: onCopyText()
        case .discard: onDiscard()
        }
    }

    @ViewBuilder
    private func button(for action: WaitingClassicNoticeAction) -> some View {
        switch action {
        case .retry:
            DocsButton(
                title: loc[.common_retry], variant: .primary, color: .brand, size: .small,
                action: { perform(.retry) }
            )
            .accessibilityIdentifier("nativeEditor.waitingClassic.retry")
        case .copyText:
            DocsButton(
                title: loc[.native_editor_waiting_classic_copy_text], variant: .outline, color: .neutral,
                size: .small, action: { perform(.copyText) }
            )
            .accessibilityIdentifier("nativeEditor.waitingClassic.copy")
        case .discard:
            DocsButton(
                title: loc[.native_editor_recovery_discard], variant: .secondary, color: .danger, size: .small,
                action: { perform(.discard) }
            )
            .accessibilityIdentifier("nativeEditor.waitingClassic.discard")
        }
    }
}
