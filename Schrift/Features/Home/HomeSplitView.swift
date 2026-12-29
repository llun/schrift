import SwiftUI

/// The open page and the newest title the server is known to hold for it.
struct OpenPageTitle: Equatable {
    let documentID: UUID
    /// The title its row was opened with.
    let listed: String?
    let server: String?

    @MainActor
    init(documentID: UUID, listed: String?, coordinator: DocumentSaveCoordinator) {
        self.documentID = documentID
        self.listed = listed
        // A page created offline keeps its route's local id after it syncs under a server one.
        server = coordinator.knownServerTitle(
            documentID: coordinator.resolvedDocumentID(forLocalID: documentID) ?? documentID)
    }
}

/// Whether the open page was renamed on the server, so the lists beside it are out of date.
/// Opening another page reloads them by itself, and the first read of an unchanged title is no rename.
func listsMissRename(from old: OpenPageTitle?, to new: OpenPageTitle?) -> Bool {
    guard let old, let new, old.documentID == new.documentID, let title = new.server else { return false }
    return title != (old.server ?? old.listed ?? "")
}

/// The documents tab on a regular width: the list beside the open document.
///
/// The search field here searches inline rather than pushing a dedicated Search screen
/// (`onSearchTap` stays nil), because the list is permanently on screen next to
/// the editor — there is nothing to navigate away from.
struct HomeSplitView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: HomeViewModel
    let serverHost: String
    /// Server origin for the editor's off-origin image gate (`imageLoadPolicy`).
    let serverOrigin: String
    /// See `EditorView.signInGeneration`.
    var signInGeneration: Int = 0
    /// The Shared list this view can show. The Mac passes it for its sidebar sources; the iPad
    /// passes it as the Shared tab's whole sidebar. Nil on the documents tab.
    var sharedViewModel: SharedViewModel? = nil
    /// Which list the sidebar opens on: Documents, or the Shared tab's Shared.
    var initialSource: MacSidebarSource = .documents
    /// The open page, held by the shell so it survives a change of width.
    @Binding var selectedRoute: DocumentEditorRoute?

    /// The documents opened here, and the Back/Forward controls over them.
    @State private var history = DocumentHistory()
    /// The source the user picked; nil keeps `initialSource`, so the Shared tab cannot be talked
    /// into listing Documents.
    @State private var pickedSource: MacSidebarSource?
    /// The Mac title bar's own sidebar toggle drives this; the iPad keeps the system's.
    @State private var columnVisibility: NavigationSplitViewVisibility = DocsPlatform.isMac ? .all : .automatic
    /// The Mac sidebar's subpages, shared by its Documents and Shared lists.
    @State private var tree: PagesTreeViewModel?
    /// Reopens the last document opened on this account and server, once per launch.
    @State private var lastOpened = LastOpenedDocumentRestorer()
    /// The document the restore opened, so only its own refusal falls back to the blank page.
    @State private var restoredDocumentID: UUID?
    /// Unfolding an iPhone Duo mid-edit loses the page's toolbar too (`CompactNavigationStack`).
    @State private var hasAppeared = false
    /// Regular on an unfolded iPhone Duo, compact on a large iPhone in landscape.
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @Environment(LocalizationStore.self) private var loc

    /// Split out of `body`: the whole split view in one expression crashes the type checker.
    private var sidebarColumn: some View {
        VStack(spacing: 0) {
            // The Mac reaches Shared from its sidebar sources; the iPad has it in the tab bar,
            // so a Shared split view there lists Shared and nothing else.
            if sharedViewModel != nil, DocsPlatform.isMac {
                MacSidebarSources(selection: sourceSelection)
            }
            if let sharedViewModel, source == .shared {
                sharedList(sharedViewModel)
            } else {
                documentList
            }
        }
        .environment(\.docsCanvasRole, DocsCanvasRole.sidebar)
        .macSidebarWidth()
        // A hairline against the page: `surfaceSunken` on `surfacePage` is 1.06:1, so the
        // column otherwise reads as a smudge on a bright display.
        .overlay(alignment: .trailing) {
            if DocsPlatform.isMac {
                Rectangle()
                    .fill(theme.colors.borderDefault)
                    .frame(width: 1)
                    .ignoresSafeArea(edges: .top)
            }
        }
        .macRemovesSystemSidebarToggle()
        .macSidebarToggle(slot: .sidebar, isVisible: columnVisibility != .detailOnly, action: toggleSidebar)
        .onAppear {
            if tree == nil { makeTree() }
            // A page carried over from the compact stack starts the trail.
            if let selectedRoute, history.current == nil { history.open(selectedRoute.document) }
        }
        // A re-login can switch accounts without rebuilding this view: start the tree over
        // so the previous account's expanded levels are not shown.
        .onChange(of: signInGeneration) {
            makeTree()
            // The trail holds the previous sign-in's rows, rights included; another account
            // must not step back into them.
            history = DocumentHistory()
        }
        // Reopen the remembered document in parallel with the sidebar refresh: a listed or
        // cached row opens immediately; an unlisted one fetches its real metadata by id.
        .task {
            async let load: Void = viewModel.loadIfStale()
            async let list: Void = showListUnlessPageOpens()
            // The remembered page is a Documents page; the Shared tab's split view starts blank.
            if initialSource == .documents { await restoreLastOpenedDocument() }
            // Nothing to reopen: no reason to wait beside a blank page.
            if !Task.isCancelled, selectedRoute == nil { showListBesideBlankPage(from: nil, to: nil) }
            _ = await (load, list)
        }
        .onChange(of: viewModel.deletedDocumentIDs) { old, new in
            for id in new.subtracting(old) { history.forget(id) }
        }
        // Moving off a document may leave a rename or edit the list has not seen; the list
        // stays mounted here, so its freshness-gated `.task` never refires. Deleting is
        // reloaded by `onDeleted` below.
        .onChange(of: selectedRoute) { old, new in
            // The restore's own document is the only one whose refusal falls back to the
            // blank page; once the user moves on, a later 404 must not clear their choice.
            if new?.document.id != restoredDocumentID { restoredDocumentID = nil }
            showListBesideBlankPage(from: old, to: new)
            if let new { lastOpened.remember(new.document.id, serverOrigin: serverOrigin) }
            if old != nil, new != nil {
                viewModel.markListStale()
                Task { await viewModel.loadIfStale() }
                refreshSharedList()
                Task { await tree?.reloadExpanded() }
            }
        }
        // A rename reaches the server while its page stays open beside the lists.
        .onChange(of: openPageTitle) { old, new in
            guard listsMissRename(from: old, to: new) else { return }
            Task { await viewModel.load() }
            refreshSharedList()
            Task { await tree?.reloadExpanded() }
        }
    }

    private var detailColumn: some View {
        Group {
            if !hasAppeared {
                theme.colors.surfacePage.ignoresSafeArea()
            } else if let selectedRoute {
                let selectedDocument = selectedRoute.document
                EditorScreen(
                    client: viewModel.client,
                    documentID: selectedDocument.id,
                    // Raw, never the localized "Untitled document": the header shows that as a
                    // placeholder, and a real string here would be saved over it.
                    title: selectedDocument.title ?? "",
                    saveCoordinator: viewModel.saveCoordinator,
                    entryIntent: selectedRoute.entryIntent,
                    diagnostics: viewModel.diagnostics,
                    availability: viewModel.availability,
                    reach: selectedDocument.linkReach,
                    serverOrigin: serverOrigin,
                    linkRole: selectedDocument.linkRole,
                    initialIsFavorite: selectedDocument.isFavorite,
                    pinRow: selectedDocument,
                    onDeleted: {
                        history.forget(selectedDocument.id)
                        self.selectedRoute = nil
                        Task { await viewModel.load() }
                        refreshSharedList()
                    },
                    onOpenDocument: { open(DocumentEditorRoute(document: $0)) },
                    onCreatedDocument: { open(DocumentEditorRoute(createdDocument: $0)) },
                    onUnavailable: { restoredDocumentUnavailable(selectedDocument.id) },
                    sidebarVisible: columnVisibility != .detailOnly,
                    signInGeneration: signInGeneration
                )
                .environment(\.documentFindIntent, selectedRoute.findIntent)
                .id(selectedDocument.id)
                // Unfolded, the iPhone Duo's crease can cross the detail even with the sidebar shown.
                .foldClearance()
            } else {
                ContentUnavailableView {
                    Label {
                        Text(loc[.home_select_document])
                    } icon: {
                        MaterialSymbol(.description, size: 52)
                    }
                }
                .foldClearance()
                .background(theme.colors.surfacePage)
            }
        }
        .background { DidAppear { hasAppeared = true } }
        .macRemovesSystemSidebarToggle()
        .macSidebarToggle(slot: .detail, isVisible: columnVisibility != .detailOnly, action: toggleSidebar)
        .toolbar {
            // A page opened from inside a document replaces it, so the way back is here.
            if showsHistory, !history.entries.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: DocsSpacing.spaceXS) {
                        historyButton(.history_back, forward: false, enabled: history.canGoBack, action: goBack)
                        historyButton(
                            .history_forward, forward: true, enabled: history.canGoForward, action: goForward)
                    }
                }
                .macTitleBarItem()
            }
        }
        // The Mac's menu bar carries the same pair; the iPad's buttons carry their own keys.
        .focusedSceneValue(\.historyBack, historyBackCommand)
        .focusedSceneValue(\.historyForward, historyForwardCommand)
        .background {
            // Not on the sidebar's button, which a hidden sidebar takes the key with. The iPad's
            // Shared tab creates nothing.
            if source == .documents {
                PageShortcut(
                    title: loc[.home_newdoc], key: "n", isEnabled: !viewModel.isCreatingDocument, action: createDocument
                )
            }
        }
    }

    /// Back and Forward are an iPad, Mac and unfolded iPhone Duo control; a large iPhone turned to
    /// landscape also gets this split view, but keeps the phone's own navigation.
    private var showsHistory: Bool {
        showsDocumentHistory(
            isMac: DocsPlatform.isMac, isPad: UIDevice.current.userInterfaceIdiom == .pad,
            hasRegularHeight: verticalSizeClass == .regular)
    }

    private var historyBackCommand: (() -> Void)? {
        guard showsHistory, history.canGoBack else { return nil }
        return { goBack() }
    }

    private var historyForwardCommand: (() -> Void)? {
        guard showsHistory, history.canGoForward else { return nil }
        return { goForward() }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarColumn
        } detail: {
            detailColumn
        }
        // The split view's own container shows through behind the status bar
        // and around the floating sidebar. Left alone it is the system
        // background, which matched only White's light page colour.
        .background(theme.colors.surfacePage.ignoresSafeArea())
        // The View menu's ⌃⌘S, which drives the same state as the title bar's toggle above.
        .focusedSceneValue(\.toggleSidebar, toggleSidebar)
    }

    private var openPageTitle: OpenPageTitle? {
        selectedRoute.map {
            OpenPageTitle(
                documentID: $0.document.id, listed: $0.document.title, coordinator: viewModel.saveCoordinator)
        }
    }

    private var documentList: some View {
        DocumentListView(
            viewModel: viewModel,
            serverHost: serverHost, serverOrigin: serverOrigin,
            // The list shows search results while its field has text.
            onSelect: {
                // On an unfolded iPhone Duo the search keyboard would cover the lower half of the page.
                if UIDevice.current.userInterfaceIdiom == .phone {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                open(DocumentEditorRoute(document: $0, searchQuery: viewModel.searchQuery))
            },
            // Creation is owned here, not passed in: a split view opens a
            // document by *selecting* it. Handing this to the tab shell's
            // push-a-path version would create the document on the server
            // and then appear to do nothing, because this idiom never
            // renders that stack. (iPad had no create action at all before.)
            onNewDocument: createDocument,
            onRetryCreate: createDocument,
            selectedDocumentID: selectedRoute?.document.id,
            onOpenCreated: { open(DocumentEditorRoute(createdDocument: $0)) },
            tree: tree,
            signInGeneration: signInGeneration
        )
    }

    /// The Shared list in the sidebar: the Mac's chosen source, or the iPad's whole Shared tab.
    @ViewBuilder
    private func sharedList(_ sharedViewModel: SharedViewModel) -> some View {
        SharedScreen(
            viewModel: sharedViewModel, serverHost: serverHost, serverOrigin: serverOrigin,
            signInGeneration: signInGeneration,
            onOpenDocument: { open(DocumentEditorRoute(document: $0)) },
            selectedDocumentID: selectedRoute?.document.id,
            tree: tree
        )
        // New document stays in the title bar and on ⌘N here too; the created one is the user's own,
        // so the Mac's sidebar moves to Documents to show it. The iPad's Shared tab lists Shared
        // only, so it creates nothing from here.
        .toolbar {
            if DocsPlatform.isMac {
                ToolbarItem(placement: .topBarTrailing) {
                    NewDocumentToolbarButton(action: createDocumentFromShared)
                        .disabled(viewModel.isCreatingDocument)
                }
                .macTitleBarItem()
            }
        }
        .focusedSceneValue(\.newDocument, viewModel.isCreatingDocument ? nil : { createDocumentFromShared() })
    }

    /// The source the sidebar lists: what the user picked, else the one this split view was built
    /// for.
    private var source: MacSidebarSource { pickedSource ?? initialSource }

    private var sourceSelection: Binding<MacSidebarSource> {
        Binding(get: { source }, set: { pickedSource = $0 })
    }

    /// The Mac sidebar's subpage tree: the Mac lists subpages under their parent, and the iPad
    /// keeps its sidebar rows flat.
    private func makeTree() {
        guard sharedViewModel != nil, DocsPlatform.isMac else { return }
        tree = makeSidebarPageTree(
            client: viewModel.client, saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser,
            availability: viewModel.availability)
    }

    private func createDocumentFromShared() {
        pickedSource = .documents
        createDocument()
    }

    /// The sidebar keeps the Shared list mounted beside the editor, so its freshness window
    /// would hide a rename or delete made there.
    private func refreshSharedList() {
        guard let sharedViewModel else { return }
        sharedViewModel.markListStale()
        if source == .shared {
            Task { await sharedViewModel.loadIfStale(sessionGeneration: signInGeneration) }
        }
    }

    /// Reopens the last document opened on this account and server, once per process. A
    /// selection already on screen — or made while an unlisted document's fetch is in flight —
    /// wins.
    private func restoreLastOpenedDocument() async {
        let signIn = viewModel.saveCoordinator.signInIsCurrent?()
        var isSavedRow = false
        guard
            let document = await lastOpened.restore(
                serverOrigin: serverOrigin,
                client: viewModel.client,
                isOffline: { viewModel.availability.isOffline },
                hasSelection: { selectedRoute != nil },
                isPendingDelete: {
                    viewModel.saveCoordinator.isListablePendingDelete(
                        documentID: $0, currentUserID: viewModel.signedInUser.userID)
                },
                knownDocument: {
                    let row = knownDocument(for: $0)
                    isSavedRow = row != nil
                    return row
                },
                signIn: signIn
            )
        else { return }
        restoredDocumentID = document.id
        open(DocumentEditorRoute(document: document))
        if isSavedRow, !viewModel.availability.isOffline {
            await lastOpened.forgetIfInTrash(
                document.id, serverOrigin: serverOrigin, client: viewModel.client, signIn: signIn)
        }
    }

    /// The real `Document` row already held by the loaded lists or account-scoped cache, or nil
    /// so the restorer fetches it from the server rather than fabricating a synthetic row.
    private func knownDocument(for documentID: UUID) -> Document? {
        let loaded =
            viewModel.pinnedDocuments + viewModel.recentDocuments
            + (sharedViewModel?.documents ?? [])
        if let row = loaded.first(where: { $0.id == documentID }) { return row }
        guard let userID = viewModel.signedInUser.userID,
            let cached = viewModel.cache.documents(fetchedFor: userID).first(where: { $0.id == documentID })
        else { return nil }
        return viewModel.saveCoordinator.pins.applyingFlags([cached], ownerUserID: userID, fetchedAt: -1).first
    }

    /// The restored document was refused (404/403): show today's blank page and forget it,
    /// silently. A document the user opened from the list keeps the editor's own terminal state.
    private func restoredDocumentUnavailable(_ documentID: UUID) {
        guard restoredDocumentID == documentID else { return }
        restoredDocumentID = nil
        history.forget(documentID)
        selectedRoute = nil
        lastOpened.forget(documentID: documentID, serverOrigin: serverOrigin)
    }

    /// The Mac title bar's sidebar toggle: the sidebar column and the detail swap places.
    private func toggleSidebar() {
        columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
    }

    /// An upright iPad hides its sidebar, which leaves "Select a document" with nothing to select.
    private func showListBesideBlankPage(from old: DocumentEditorRoute?, to new: DocumentEditorRoute?) {
        guard !DocsPlatform.isMac,
            let visibility = splitListVisibility(hadDocument: old != nil, hasDocument: new != nil)
        else { return }
        columnVisibility = visibility
    }

    /// A remembered page usually opens at once and must not find the list beside it; one that has
    /// to be fetched can take long, so the list does not wait for it.
    private func showListUnlessPageOpens() async {
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled, selectedRoute == nil else { return }
        showListBesideBlankPage(from: nil, to: nil)
    }

    /// Opens `route` — from the list, a link inside a document, a subpage or a new document — and
    /// records it in this window's trail, so Back returns here later.
    private func open(_ route: DocumentEditorRoute) {
        history.open(route.document)
        selectedRoute = route
    }

    /// Back and Forward move the trail's cursor. They deliberately do not go through `open`, which
    /// would append the page they land on and drop the entries ahead of it.
    private func goBack() {
        guard let document = history.back() else { return }
        selectedRoute = DocumentEditorRoute(document: document)
    }

    private func goForward() {
        guard let document = history.forward() else { return }
        selectedRoute = DocumentEditorRoute(document: document)
    }

    /// A toolbar history control. The bundled glyph subset has no `arrow_forward`, so Forward is
    /// the Back chevron mirrored — the same shape turned round rather than a second icon family.
    private func historyButton(
        _ label: L10nKey, forward: Bool, enabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ToolbarIcon(.arrow_back_ios_new, flipped: forward)
        }
        .disabled(!enabled)
        .buttonBorderShape(.circle)
        .documentHistoryShortcut(forward: forward)
        .accessibilityLabel(loc[label])
        .accessibilityInputLabels([loc[label]])
        .help(loc[label])
        .toolbarIconTint()
    }

    /// Creates a document and selects it — the split view's idiom for opening one.
    private func createDocument() {
        Task {
            if let document = await viewModel.createDocument() {
                open(DocumentEditorRoute(createdDocument: document))
            }
        }
    }
}

/// Whether the split view carries Back and Forward (`HomeSplitView.showsHistory`).
func showsDocumentHistory(isMac: Bool, isPad: Bool, hasRegularHeight: Bool) -> Bool {
    isMac || isPad || hasRegularHeight
}

/// The iPad's sidebar follows the page beside it: shown while no document is open, handed back to
/// the system when one opens, and otherwise left as the user has it (nil).
func splitListVisibility(hadDocument: Bool, hasDocument: Bool) -> NavigationSplitViewVisibility? {
    if !hasDocument { return .all }
    return hadDocument ? nil : .automatic
}

/// A key for a command that acts on the page behind whatever covers it: ⌘N for the whole Documents
/// tab, whether or not a New document button is on screen (a hidden sidebar and a pushed page both
/// cover it), and ⌘R (`ReloadShortcut`). A zero-size control carries the key, as
/// `DocumentFindShortcut` does. The Mac has its menus.
struct PageShortcut: View {
    let title: String
    let key: KeyEquivalent
    let isEnabled: Bool
    let action: () -> Void

    /// Both change what is on screen, so not from under anything that covers it.
    @FocusedValue(\.sheetCoversWindow) private var sheetCoversWindow
    @FocusedValue(\.editorCoversDocument) private var editorCoversDocument
    @FocusedValue(\.documentPresentsOverPage) private var documentPresentsOverPage

    private var isCovered: Bool {
        macDocumentCovered(
            sheetCoversWindow: sheetCoversWindow == true, editorCoversDocument: editorCoversDocument,
            documentPresentsOverPage: documentPresentsOverPage)
    }

    var body: some View {
        #if targetEnvironment(macCatalyst)
            EmptyView()
        #else
            Button(title, action: action)
                .keyboardShortcut(key, modifiers: .command)
                .disabled(!isEnabled || isCovered)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        #endif
    }
}

/// ⌘R on iPad: the load the list on screen publishes, as the Mac's View > Reload runs it.
struct ReloadShortcut: View {
    @FocusedValue(\.reloadScreen) private var reloadScreen
    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        PageShortcut(title: loc[.mac_reload], key: "r", isEnabled: reloadScreen != nil) { reloadScreen?() }
    }
}

extension View {
    /// ⌘[ and ⌘] on the iPad's history buttons. The Mac's menu bar carries the same pair
    /// (`MacMenuCommands`), and a toolbar shortcut beside it would fire twice.
    @ViewBuilder func documentHistoryShortcut(forward: Bool) -> some View {
        #if targetEnvironment(macCatalyst)
            self
        #else
            keyboardShortcut(KeyEquivalent(forward ? "]" : "["), modifiers: .command)
        #endif
    }
}

#Preview {
    HomeSplitView(
        viewModel: HomeViewModel(client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)),
        serverHost: "docs.llun.dev",
        serverOrigin: "https://docs.llun.dev",
        selectedRoute: .constant(nil)
    )
    .environment(LocalizationStore())
    .environment(AttachmentLoader.inert())
    .environment(ImageLoader.inert())
}
