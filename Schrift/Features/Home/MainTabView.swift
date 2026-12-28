import SwiftUI

func documentRowDate(_ document: Document, locale: Locale, relativeTo now: Date = Date()) -> String {
    RelativeDateFormatterCache.shared.string(for: document.listUpdatedAt, relativeTo: now, locale: locale)
}

/// The primary destinations, in their system tab-bar order. Profile is always last.
enum AppTab: Hashable {
    case docs
    case shared
    case profile
}

/// Destinations on Home's compact-width navigation stack.
enum HomeRoute: Hashable {
    case search
    case document(DocumentEditorRoute)
}

/// The page a regular width shows for a compact stack, and the stack a selection made there
/// leaves behind: one path serves both widths, so resizing an iPad window or turning a large
/// iPhone keeps the open page.
///
/// Properties, so the split view gets `$path.openPage`: SwiftUI can tell that binding has not
/// changed, where one made of closures is new on every pass and can keep the shell redrawing.
extension [HomeRoute] {
    var openPage: DocumentEditorRoute? {
        get {
            guard case .document(let route) = last else { return nil }
            return route
        }
        set { self = newValue.map { [.document($0)] } ?? [] }
    }
}

extension [DocumentEditorRoute] {
    var openPage: DocumentEditorRoute? {
        get { last }
        set { self = newValue.map { [$0] } ?? [] }
    }
}

/// The page beside Profile's list on an unfolded iPhone Duo, which starts on the account.
extension [ProfileRoute] {
    var openPage: ProfileRoute {
        get { last ?? .account }
        set { self = [newValue] }
    }
}

/// Tells the downloader when to pause and when to go on. A view of its own, so none of these
/// changes redraws the shell.
private struct OfflineDownloadUpdates: View {
    let downloader: OfflineDownloader
    let availability: OnlineAvailability
    let pins: DocumentPinCoordinator
    let signInGeneration: Int
    @Environment(\.scenePhase) private var scenePhase

    private struct Conditions: Equatable {
        let isActive: Bool
        /// Not `isOffline`: a drop shorter than a frame pauses the download as well.
        let availability: OnlineAvailability.Token
        /// Moves when the signed-in account is learned, which `SignedInUserStore` does not announce.
        let identity: Int
        let signInGeneration: Int
    }

    var body: some View {
        let conditions = Conditions(
            isActive: scenePhase != .background, availability: availability.token,
            identity: pins.revision,
            signInGeneration: signInGeneration)
        Color.clear
            .onAppear { update(conditions) }
            .onChange(of: conditions) { _, now in update(now) }
            // The shell can go without a sign-out (`UnsupportedServerView`).
            .onDisappear { downloader.update(isActive: false, signInGeneration: signInGeneration) }
    }

    private func update(_ now: Conditions) {
        downloader.update(isActive: now.isActive, signInGeneration: now.signInGeneration)
    }
}

/// A native system tab shell with independent navigation state per primary destination.
/// Home owns compact-width Search, so opening a result and going back preserves the query.
/// Regular-width Home keeps its split view and inline sidebar search.
struct MainTabView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: HomeViewModel
    let serverHost: String
    /// Server origin for the editor's off-origin image gate (`imageLoadPolicy`).
    let serverOrigin: String
    /// Advanced by every sign-in, including one made through the re-login sheet — which this
    /// shell survives, so a tab holding account-scoped state must be told to re-read it.
    /// Required, not defaulted — see `ProfileScreen.signInGeneration`.
    let signInGeneration: Int
    /// The re-login sheet is waiting. A window shows one sheet at a time, so on the Mac Settings
    /// closes for it (and stays closed: a second hand-over back could be dropped mid-dismissal).
    var reauthenticationPending = false
    /// Settings is on screen (Mac), until its sheet has finished dismissing; RootView holds the
    /// re-login sheet back meanwhile.
    var settingsOnScreen: Binding<Bool> = .constant(false)
    var onSignOut: () -> Void = {}

    @State private var selectedTab: AppTab = .docs
    @State private var docsPath: [HomeRoute] = []
    @State private var sharedPath: [DocumentEditorRoute] = []
    @State private var profilePath: [ProfileRoute] = []
    @State private var profileFold: FoldLayout.Fold?
    @State private var showsSettings = false

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    // Built once and retained, so loaded state and recent searches
    // survive switching away and back regardless of what the system does with
    // unselected tab content.
    @State private var searchViewModel: SearchViewModel
    @State private var sharedViewModel: SharedViewModel
    @State private var profileViewModel: ProfileViewModel
    @State private var attachmentsViewModel: AttachmentsViewModel
    @State private var recentlyDeletedViewModel: RecentlyDeletedViewModel
    @State private var offlineDownloader: OfflineDownloader

    init(
        viewModel: HomeViewModel, serverHost: String, serverOrigin: String, signInGeneration: Int,
        reauthenticationPending: Bool = false, settingsOnScreen: Binding<Bool> = .constant(false),
        onSignOut: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.serverHost = serverHost
        self.serverOrigin = serverOrigin
        self.signInGeneration = signInGeneration
        self.reauthenticationPending = reauthenticationPending
        self.settingsOnScreen = settingsOnScreen
        self.onSignOut = onSignOut
        // The coordinator so these tabs can strike through a document whose deletion is
        // queued, and offer the undo. Home's own list reads it directly (it owns the
        // coordinator); these two are given it here.
        _searchViewModel = State(
            initialValue: SearchViewModel(
                client: viewModel.client, saveCoordinator: viewModel.saveCoordinator,
                availability: viewModel.availability))
        _sharedViewModel = State(
            initialValue: SharedViewModel(
                client: viewModel.client, saveCoordinator: viewModel.saveCoordinator,
                availability: viewModel.availability))
        _profileViewModel = State(
            initialValue: ProfileViewModel(
                client: viewModel.client,
                onSignedInUserChanged: { [saveCoordinator = viewModel.saveCoordinator, user = viewModel.signedInUser] in
                    if let id = user.userID { saveCoordinator.fileWaitingDrafts(of: id) }
                    saveCoordinator.pins.sessionIdentityDidChange()
                    // An edit parked under this account while another was signed in is only
                    // replayable now that Profile's fetch has named it.
                    Task { await saveCoordinator.syncPendingDrafts() }
                }))
        _attachmentsViewModel = State(
            initialValue: AttachmentsViewModel(
                serverOrigin: serverOrigin, signedInUser: viewModel.signedInUser,
                client: viewModel.client, listCache: viewModel.cache,
                childrenCache: DocumentChildrenCacheStore(serverOrigin: serverOrigin),
                isPendingDelete: { [saveCoordinator = viewModel.saveCoordinator, user = viewModel.signedInUser] in
                    saveCoordinator.isListablePendingDelete(documentID: $0, currentUserID: user.userID)
                }))
        _recentlyDeletedViewModel = State(
            initialValue: RecentlyDeletedViewModel(
                client: viewModel.client, availability: viewModel.availability,
                saveCoordinator: viewModel.saveCoordinator))
        _offlineDownloader = State(
            initialValue: OfflineDownloader(
                client: viewModel.client, saveCoordinator: viewModel.saveCoordinator,
                availability: viewModel.availability, signedInUser: viewModel.signedInUser))
    }

    var body: some View {
        Group {
            if DocsPlatform.isMac {
                macShell
            } else {
                tabShell
            }
        }
        .background {
            OfflineDownloadUpdates(
                downloader: offlineDownloader, availability: viewModel.availability,
                pins: viewModel.saveCoordinator.pins, signInGeneration: signInGeneration)
        }
        .onChange(of: signInGeneration) { recentlyDeletedViewModel.signInChanged() }
    }

    /// The Mac has no tab bar: one split view whose sidebar leads with Documents and Shared, and
    /// Profile becomes the Settings sheet (⌘,).
    private var macShell: some View {
        HomeSplitView(
            viewModel: viewModel, serverHost: serverHost, serverOrigin: serverOrigin,
            signInGeneration: signInGeneration, sharedViewModel: sharedViewModel,
            selectedRoute: $docsPath.openPage
        )
        .macTitleBar()
        .sheet(
            isPresented: Binding(
                get: { showsSettings && !reauthenticationPending },
                set: { if !$0 { showsSettings = false } }
            ),
            onDismiss: {
                showsSettings = false
                settingsOnScreen.wrappedValue = false
            }
        ) {
            NavigationStack {
                profileScreen()
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(loc[.common_close]) { showsSettings = false }
                                .keyboardShortcut(.cancelAction)
                        }
                    }
            }
            .frame(minWidth: 560, idealWidth: 560, minHeight: 520, idealHeight: 520)
            // Handed over explicitly, as RootView does for its re-login sheet.
            .environment(loc)
            .onAppear { settingsOnScreen.wrappedValue = true }
        }
        .onChange(of: reauthenticationPending) { _, pending in
            if pending { showsSettings = false }
        }
        .focusedSceneValue(\.openSettings, reauthenticationPending ? nil : { openSettings() })
        // What is on screen, not what was asked for: a request refused over another sheet
        // must not hold the menu commands back.
        .focusedSceneValue(\.sheetCoversWindow, settingsOnScreen.wrappedValue || reauthenticationPending)
    }

    /// A request refused because another sheet was up leaves `showsSettings` set with nothing on
    /// screen, so a repeat is cleared first and re-asked on the next turn of the run loop.
    private func openSettings() {
        guard !settingsOnScreen.wrappedValue else { return }
        guard showsSettings else {
            showsSettings = true
            return
        }
        showsSettings = false
        Task { @MainActor in showsSettings = true }
    }

    private var tabShell: some View {
        TabView(selection: $selectedTab) {
            Tab(value: AppTab.docs) {
                docsTab
            } label: {
                tabLabel(loc[.home_title], icon: .description)
            }

            Tab(value: AppTab.shared) {
                sharedTab
            } label: {
                tabLabel(loc[.shared_title], icon: .group)
            }

            Tab(value: AppTab.profile) {
                profileTab
            } label: {
                tabLabel(loc[.common_profile], icon: .account_circle)
            }
        }
        .tint(theme.colors.brandFill)
        .tabBarMinimizeBehavior(.onScrollDown)
        .background { ReloadShortcut() }
        .focusedSceneValue(\.sheetCoversWindow, reauthenticationPending)
    }

    // MARK: - Tabs

    /// On a regular width this is the split view (list beside editor); on a
    /// compact one the list pushes the editor. Both are inside the docs tab, so
    /// iPad now reaches every other tab too — it previously had no tab bar at all.
    @ViewBuilder
    private var docsTab: some View {
        if horizontalSizeClass == .regular {
            // The split view owns its own create action: it opens a document by
            // selecting it, not by pushing onto this shell's path.
            HomeSplitView(
                viewModel: viewModel, serverHost: serverHost, serverOrigin: serverOrigin,
                signInGeneration: signInGeneration,
                selectedRoute: $docsPath.openPage)
        } else {
            CompactNavigationStack(path: $docsPath) {
                DocumentListView(
                    viewModel: viewModel,
                    serverHost: serverHost, serverOrigin: serverOrigin,
                    onSelect: { docsPath.append(.document(DocumentEditorRoute(document: $0))) },
                    onSearchTap: { docsPath.append(.search) },
                    onNewDocument: createDocument,
                    onRetryCreate: createDocument
                )
                .navigationDestination(for: HomeRoute.self) { route in
                    switch route {
                    case .search:
                        SearchScreen(
                            viewModel: searchViewModel, serverHost: serverHost, serverOrigin: serverOrigin,
                            signInGeneration: signInGeneration,
                            onOpenDocument: {
                                docsPath.append(
                                    .document(DocumentEditorRoute(document: $0, searchQuery: searchViewModel.query)))
                            }
                        )
                    case .document(let route):
                        editorScreen(for: route, onOpen: { docsPath.append(.document($0)) }) {
                            _ = docsPath.popLast()
                        }
                    }
                }
            }
            // Popping back from an editor (or Search) may leave a rename the list has not seen,
            // so a shrinking path marks the list stale and fetches once regardless of the 30 s freshness window.
            .onChange(of: docsPath.count) { old, new in
                if new < old {
                    viewModel.markListStale()
                    Task { await viewModel.loadIfStale() }
                }
            }
            .background {
                PageShortcut(
                    title: loc[.home_newdoc], key: "n", isEnabled: !viewModel.isCreatingDocument, action: createDocument
                )
            }
        }
    }

    /// On a regular width Shared is the same split view as Documents — its list beside the page
    /// it opens, rather than a full-width list that pushes the editor over it. A compact width
    /// keeps the stack.
    @ViewBuilder
    private var sharedTab: some View {
        if horizontalSizeClass == .regular {
            HomeSplitView(
                viewModel: viewModel, serverHost: serverHost, serverOrigin: serverOrigin,
                signInGeneration: signInGeneration, sharedViewModel: sharedViewModel, initialSource: .shared,
                selectedRoute: $sharedPath.openPage)
        } else {
            CompactNavigationStack(path: $sharedPath) {
                SharedScreen(
                    viewModel: sharedViewModel, serverHost: serverHost, serverOrigin: serverOrigin,
                    signInGeneration: signInGeneration,
                    onOpenDocument: { sharedPath.append(DocumentEditorRoute(document: $0)) }
                )
                .navigationDestination(for: DocumentEditorRoute.self) { route in
                    editorScreen(for: route, onOpen: { sharedPath.append($0) }) { _ = sharedPath.popLast() }
                }
            }
        }
    }

    /// Profile pushes its account detail and the attachments list. On an unfolded iPhone Duo they
    /// open on the other side of the crease instead, starting with the account; `profilePath` holds
    /// the choice in both shapes, so folding and unfolding keep the page.
    private var profileTab: some View {
        let panes = FoldLayout.panes(profileFold)
        return HStack(spacing: 0) {
            NavigationStack(path: panes == nil ? $profilePath : .constant([])) {
                profileScreen(selection: panes == nil ? nil : $profilePath.openPage)
                    // The tab bar beside the other pane insets this one too, though they never meet.
                    .ignoresSafeArea(.container, edges: panes == nil ? [] : .trailing)
            }
            .frame(width: panes?.leading)
            if let panes {
                NavigationStack { profileDestination(profilePath.openPage) }
                    // A page's own state belongs to that page.
                    .id(profilePath.openPage)
                    .frame(width: panes.trailing)
                    .padding(.leading, panes.gap)
            }
        }
        .safeAreaPadding(FoldLayout.paneFallbackClearance(profileFold))
        // As wide as the tab, not as the two fixed panes: the fold is measured here, so panes that
        // set their own width would never hear of a new one.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(theme.colors.surfacePage)
        .foldAware { profileFold = $0 }
    }

    /// Profile and the screens it pushes; the iPhone and iPad tab, and the Mac Settings sheet.
    private func profileScreen(selection: Binding<ProfileRoute>? = nil) -> some View {
        ProfileScreen(
            viewModel: profileViewModel,
            serverHost: serverHost,
            isOffline: viewModel.isOffline,
            signInGeneration: signInGeneration,
            onSignOut: {
                // Before the cached pages are wiped, so nothing is written after them.
                offlineDownloader.stop()
                onSignOut()
            },
            onWorkOfflineChanged: { viewModel.availability.preferencesChanged() },
            saveCoordinator: viewModel.saveCoordinator,
            offlineDownloader: offlineDownloader,
            selection: selection
        )
        .navigationDestination(for: ProfileRoute.self) { profileDestination($0) }
    }

    @ViewBuilder
    private func profileDestination(_ route: ProfileRoute) -> some View {
        switch route {
        case .account:
            AccountScreen(
                user: profileViewModel.user,
                serverHost: serverHost,
                // The origin the app already derived for the image gate
                // — no second source of truth for where the server is.
                serverURL: URL(string: serverOrigin),
                onRetry: { Task { await profileViewModel.load() } }
            )
        case .attachments:
            AttachmentsScreen(
                viewModel: attachmentsViewModel, isOffline: viewModel.availability.isOffline,
                signInGeneration: signInGeneration,
                onOpenDocument: openDocumentFromProfile)
        case .recentlyDeleted:
            RecentlyDeletedScreen(
                viewModel: recentlyDeletedViewModel, isOffline: viewModel.availability.isOffline,
                signInGeneration: signInGeneration,
                onOpenDocument: openDocumentFromProfile)
        }
    }

    /// A restored page opens on the Documents tab: Profile's own stack has no editor on it, and
    /// the page belongs beside its siblings anyway. On the Mac the Settings sheet closes first,
    /// so the page is not opened under it.
    private func openDocumentFromProfile(_ document: Document) {
        showsSettings = false
        selectedTab = .docs
        docsPath.append(.document(DocumentEditorRoute(document: document)))
    }

    // MARK: - Shared pieces

    /// Material Symbols are the app's icon set, so a tab's glyph is the bundled
    /// font rendered to a template image — `Image(systemName:)` is never used
    /// here. Fixed size: the system lays the tab bar out and scales its own
    /// labels.
    private func tabLabel(_ title: String, icon: MaterialIcon) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(uiImage: icon.uiImage(pointSize: 24) ?? UIImage())
        }
    }

    /// One builder for Home (including Search) and Shared, so the editor
    /// is configured identically no matter which tab it was reached from.
    ///
    /// Editors arrive with the system's standard slide. Documents used to zoom open from their
    /// row, but popping the zoom on iOS 26 intermittently left the bar in its collapsed state, so
    /// Home's large title went missing on return until the list was dragged; the slide never does.
    private func editorScreen(
        for route: DocumentEditorRoute, onOpen: @escaping (DocumentEditorRoute) -> Void,
        onDeleted: @escaping () -> Void
    ) -> some View {
        let document = route.document
        return EditorScreen(
            client: viewModel.client,
            documentID: document.id,
            // Raw, never the localized "Untitled document": the header shows that as a
            // placeholder, and a real string here would be saved over the empty title.
            title: document.title ?? "",
            saveCoordinator: viewModel.saveCoordinator,
            entryIntent: route.entryIntent,
            diagnostics: viewModel.diagnostics,
            availability: viewModel.availability,
            reach: document.linkReach,
            serverOrigin: serverOrigin,
            linkRole: document.linkRole,
            initialIsFavorite: document.isFavorite,
            pinRow: document,
            onDeleted: {
                onDeleted()
                Task { await viewModel.load() }
            },
            onOpenDocument: { onOpen(DocumentEditorRoute(document: $0)) },
            onCreatedDocument: { onOpen(DocumentEditorRoute(createdDocument: $0)) },
            signInGeneration: signInGeneration
        )
        .environment(\.documentFindIntent, route.findIntent)
        // The editor is a full-screen surface: the tab bar steps aside for it,
        // and returns when the stack pops. Its navigation bar is the system's
        // now, so nothing here hides it — and with no hidden bar there is no
        // disabled edge-swipe to restore.
        .toolbar(.hidden, for: .tabBar)
    }

    private func createDocument() {
        Task {
            if let document = await viewModel.createDocument() {
                docsPath.append(.document(DocumentEditorRoute(createdDocument: document)))
            }
        }
    }
}

#Preview {
    MainTabView(
        viewModel: HomeViewModel(client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)),
        serverHost: "docs.llun.dev",
        serverOrigin: "https://docs.llun.dev",
        signInGeneration: 0
    )
    .environment(LocalizationStore())
    .environment(AppearanceStore())
    .environment(ThemeStore())
    .environment(AttachmentLoader.inert())
    .environment(ImageLoader.inert())
}
