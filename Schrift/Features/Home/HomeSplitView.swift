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
    /// Set on the Mac, where this view is the whole window: the sidebar then leads with its
    /// sources (Documents, Shared) and lists the chosen one. Nil on the iPad, which reaches
    /// Shared through its tab bar.
    var sharedViewModel: SharedViewModel? = nil

    @State private var selectedRoute: DocumentEditorRoute?
    @State private var source: MacSidebarSource = .documents
    /// The Mac title bar's own sidebar toggle drives this; the iPad keeps the system's.
    @State private var columnVisibility: NavigationSplitViewVisibility = DocsPlatform.isMac ? .all : .automatic
    /// The Mac sidebar's subpages, shared by its Documents and Shared lists.
    @State private var tree: PagesTreeViewModel?
    /// Reopens the last document opened on this account and server, once per launch.
    @State private var lastOpened = LastOpenedDocumentRestorer()
    /// The document the restore opened, so only its own refusal falls back to the blank page.
    @State private var restoredDocumentID: UUID?

    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                if let sharedViewModel {
                    MacSidebarSources(selection: $source)
                    if source == .shared {
                        SharedScreen(
                            viewModel: sharedViewModel, serverHost: serverHost,
                            signInGeneration: signInGeneration,
                            onOpenDocument: { selectedRoute = DocumentEditorRoute(document: $0) },
                            selectedDocumentID: selectedRoute?.document.id,
                            tree: tree
                        )
                        // New doc stays in the title bar and on ⌘N here too; the new document
                        // is the user's own, so the sidebar moves to Documents to show it.
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                NewDocumentToolbarButton(action: createDocumentFromShared)
                                    .disabled(viewModel.isCreatingDocument)
                            }
                            .macTitleBarItem()
                        }
                        .focusedSceneValue(
                            \.newDocument, viewModel.isCreatingDocument ? nil : { createDocumentFromShared() })
                    } else {
                        documentList
                    }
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
            .onAppear { if tree == nil { makeTree() } }
            // A re-login can switch accounts without rebuilding this view: start the tree over
            // so the previous account's expanded levels are not shown.
            .onChange(of: signInGeneration) { makeTree() }
            // Reopen the remembered document in parallel with the sidebar refresh: a listed or
            // cached row opens immediately; an unlisted one fetches its real metadata by id.
            .task {
                async let load: Void = viewModel.loadIfStale()
                await restoreLastOpenedDocument()
                _ = await load
            }
            // Moving off a document may leave a rename or edit the list has not seen; the list
            // stays mounted here, so its freshness-gated `.task` never refires. Deleting is
            // reloaded by `onDeleted` below.
            .onChange(of: selectedRoute) { old, new in
                // The restore's own document is the only one whose refusal falls back to the
                // blank page; once the user moves on, a later 404 must not clear their choice.
                if new?.document.id != restoredDocumentID { restoredDocumentID = nil }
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
        } detail: {
            Group {
                if let selectedRoute {
                    let selectedDocument = selectedRoute.document
                    EditorScreen(
                        client: viewModel.client,
                        documentID: selectedDocument.id,
                        // Raw, never the localized "Untitled document": the header shows that
                        // as a placeholder, and a real string here would be saved over it.
                        title: selectedDocument.title ?? "",
                        saveCoordinator: viewModel.saveCoordinator,
                        entryIntent: selectedRoute.entryIntent,
                        diagnostics: viewModel.diagnostics,
                        availability: viewModel.availability,
                        reach: selectedDocument.linkReach,
                        serverHost: serverHost,
                        serverOrigin: serverOrigin,
                        linkRole: selectedDocument.linkRole,
                        initialIsFavorite: selectedDocument.isFavorite,
                        pinRow: selectedDocument,
                        onDeleted: {
                            self.selectedRoute = nil
                            Task { await viewModel.load() }
                            refreshSharedList()
                        },
                        onOpenDocument: { self.selectedRoute = DocumentEditorRoute(document: $0) },
                        onCreatedDocument: { self.selectedRoute = DocumentEditorRoute(createdDocument: $0) },
                        onUnavailable: { restoredDocumentUnavailable(selectedDocument.id) },
                        sidebarVisible: columnVisibility != .detailOnly,
                        signInGeneration: signInGeneration
                    )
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
            .macRemovesSystemSidebarToggle()
            .macSidebarToggle(slot: .detail, isVisible: columnVisibility != .detailOnly, action: toggleSidebar)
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
            serverHost: serverHost,
            onSelect: { selectedRoute = DocumentEditorRoute(document: $0) },
            // Creation is owned here, not passed in: a split view opens a
            // document by *selecting* it. Handing this to the tab shell's
            // push-a-path version would create the document on the server
            // and then appear to do nothing, because this idiom never
            // renders that stack. (iPad had no create action at all before.)
            onNewDocument: createDocument,
            onRetryCreate: createDocument,
            selectedDocumentID: macSelectedDocumentID,
            onOpenCreated: { selectedRoute = DocumentEditorRoute(createdDocument: $0) },
            tree: tree
        )
    }

    /// The open document, which the sidebar marks on the Mac only (the iPad keeps its rows plain).
    private var macSelectedDocumentID: UUID? {
        #if targetEnvironment(macCatalyst)
            selectedRoute?.document.id
        #else
            nil
        #endif
    }

    /// The Mac sidebar's subpage tree; the iPad (no `sharedViewModel`) has none.
    private func makeTree() {
        guard sharedViewModel != nil else { return }
        tree = makeSidebarPageTree(
            client: viewModel.client, saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser)
    }

    private func createDocumentFromShared() {
        source = .documents
        createDocument()
    }

    /// The Mac sidebar keeps the Shared list mounted beside the editor, so its freshness window
    /// would hide a rename or delete made there; the iPad has no Shared list here.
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
        selectedRoute = DocumentEditorRoute(document: document)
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
        selectedRoute = nil
        lastOpened.forget(documentID: documentID, serverOrigin: serverOrigin)
    }

    /// The Mac title bar's sidebar toggle: the sidebar column and the detail swap places.
    private func toggleSidebar() {
        columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
    }

    /// Creates a document and selects it — the split view's idiom for opening one.
    private func createDocument() {
        Task {
            if let document = await viewModel.createDocument() {
                selectedRoute = DocumentEditorRoute(createdDocument: document)
            }
        }
    }
}

#Preview {
    HomeSplitView(
        viewModel: HomeViewModel(client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)),
        serverHost: "docs.llun.dev",
        serverOrigin: "https://docs.llun.dev"
    )
    .environment(LocalizationStore())
    .environment(AttachmentLoader.inert())
    .environment(ImageLoader.inert())
}
