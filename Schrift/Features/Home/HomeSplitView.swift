import SwiftUI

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
    /// The Mac sidebar's subpages, shared by its Documents and Shared lists.
    @State private var tree: PagesTreeViewModel?
    /// Reopens the last document opened on this account and server, once per launch.
    @State private var lastOpened = LastOpenedDocumentRestorer()
    /// The document the restore opened, so only its own refusal falls back to the blank page.
    @State private var restoredDocumentID: UUID?

    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        NavigationSplitView {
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
            .onAppear { if tree == nil { makeTree() } }
            // A re-login can switch accounts without rebuilding this view: start the tree over
            // so the previous account's expanded levels are not shown.
            .onChange(of: signInGeneration) { makeTree() }
            // The remembered document can only be validated against a list that is this
            // account's own answer; a fresh install's first fetch lands after this view appears.
            // Try the cache first so a launch with one opens without waiting for the fetch.
            .task {
                restoreLastOpenedDocument()
                await viewModel.loadIfStale()
                restoreLastOpenedDocument()
            }
            .onChange(of: viewModel.hasKnownFetchedList) { _, known in
                if known { restoreLastOpenedDocument() }
            }
            // Moving off a document may leave a rename or edit the list has not seen; the list
            // stays mounted here, so its freshness-gated `.task` never refires. Deleting is
            // reloaded by `onDeleted` below.
            .onChange(of: selectedRoute) { old, new in
                if let new { lastOpened.remember(new.document.id, serverOrigin: serverOrigin) }
                if old != nil, new != nil {
                    viewModel.markListStale()
                    Task { await viewModel.loadIfStale() }
                    refreshSharedList()
                    Task { await tree?.reloadExpanded() }
                }
            }
        } detail: {
            if let selectedRoute {
                let selectedDocument = selectedRoute.document
                EditorScreen(
                    client: viewModel.client,
                    documentID: selectedDocument.id,
                    title: selectedDocument.title ?? loc[.common_untitled],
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
        // The split view's own container shows through behind the status bar
        // and around the floating sidebar. Left alone it is the system
        // background, which matched only White's light page colour.
        .background(theme.colors.surfacePage.ignoresSafeArea())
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

    /// Reopens the last document opened on this account and server, once per launch. A
    /// selection already on screen — a deep link, a shared document, the user's own tap — wins.
    private func restoreLastOpenedDocument() {
        let userID = viewModel.signedInUser.userID
        let cached = userID.map { viewModel.cache.documents(fetchedFor: $0) } ?? []
        let documents = viewModel.pinnedDocuments + viewModel.recentDocuments + cached
        guard
            let documentID = lastOpened.restore(
                serverOrigin: serverOrigin,
                hasSelection: selectedRoute != nil,
                listIsKnown: viewModel.isListKnownForSignedInUser,
                contains: { id in documents.contains { $0.id == id } },
                isPendingDelete: {
                    viewModel.saveCoordinator.isListablePendingDelete(
                        documentID: $0, currentUserID: userID)
                }
            ),
            let document = documents.first(where: { $0.id == documentID })
        else { return }
        restoredDocumentID = documentID
        selectedRoute = DocumentEditorRoute(document: document)
    }

    /// The restored document was refused (404/403): show today's blank page and forget it,
    /// silently. A document the user opened from the list keeps the editor's own terminal state.
    private func restoredDocumentUnavailable(_ documentID: UUID) {
        guard restoredDocumentID == documentID else { return }
        restoredDocumentID = nil
        selectedRoute = nil
        lastOpened.forget(serverOrigin: serverOrigin)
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
