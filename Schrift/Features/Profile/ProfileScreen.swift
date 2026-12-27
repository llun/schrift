import SwiftUI

struct ProfileScreen: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: ProfileViewModel
    let serverHost: String
    var isOffline: Bool = false
    /// Changes whenever a sign-in replaces the session — including one made through the
    /// re-login sheet, which this screen survives. See the `.task` below. **Required, not
    /// defaulted**, for the same reason `serverOrigin` is at the image-render sites: a call
    /// site that forgets it would silently reinstate a cross-account disclosure, and no test
    /// covers SwiftUI plumbing. Make it a compile error instead.
    let signInGeneration: Int
    var onSignOut: () -> Void
    var onWorkOfflineChanged: (() -> Void)? = nil
    /// The coordinator that owns the draft store. Optional so previews and
    /// tests can render the screen without one; the recovery row only appears
    /// when a coordinator reports quarantined drafts.
    var saveCoordinator: DocumentSaveCoordinator? = nil
    /// Nil in previews and tests, which then show no download row.
    var offlineDownloader: OfflineDownloader? = nil
    /// Beside its pages (an unfolded iPhone Duo): the page showing there, which a row changes
    /// instead of pushing. Nil where the rows push.
    var selection: Binding<ProfileRoute>? = nil

    @AppStorage("schrift.workOffline") private var workOffline: Bool = false

    @State private var isConfirmingDisconnect = false
    @State private var showAppearanceSheet = false
    @State private var showLanguageSheet = false
    @State private var showThemeSheet = false
    /// Whether the draft store is holding unreadable blobs. Sticky until an
    /// explicit successful recovery, so the row stays visible across launches.
    @State private var holdsUnreadableDrafts = false
    /// The outcome of the last recovery attempt, or nil when no alert is shown.
    @State private var recoverySucceeded: Bool? = nil
    /// Computed once per recovery attempt: scanning the replica manifests is disk I/O.
    @State private var offersSetAside = false
    @State private var recoveredBySettingAside = false
    @State private var diagnosticsCopied = false
    /// The Appearance sheet is a fitted detent sized to its three rows. It has to
    /// grow with the text inside it, or the last option falls below the fold at
    /// larger sizes with no way to reach it.
    @ScaledMetric(relativeTo: .body) private var appearanceSheetHeight: CGFloat = 280

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var columnTitleScrolledAway = false
    @Environment(LocalizationStore.self) private var loc
    @Environment(AppearanceStore.self) private var appearance
    @Environment(ThemeStore.self) private var themeStore

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DocsSpacing.spaceLG) {
                    if titlesColumn { columnTitle }
                    userSection
                    filesSection
                    preferencesSection
                    offlineSection
                    serverSection
                    aboutSection
                    signOutSection
                }
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.top, DocsSpacing.space3xs)
                .padding(.bottom, DocsSpacing.spaceMD)
                .frame(maxWidth: DocsSpacing.settingsColumnMaxWidth)
                .frame(maxWidth: .infinity)
            }
            .onScrollGeometryChange(for: Bool.self) {
                $0.contentOffset.y + $0.contentInsets.top > DocsSpacing.rowMinHeight
            } action: { _, passed in
                columnTitleScrolledAway = passed
            }
        }
        // Claim the full width the removed NavBar used to define, or the
        // screen sizes to its widest child and starves the title.
        .frame(maxWidth: .infinity)
        .background(theme.colors.surfacePage)
        // On the Mac this screen is the Settings sheet (⌘,).
        .navigationTitle(loc[DocsPlatform.isMac ? .settings_title : .profile_title])
        .modifier(ProfileColumnTitleBar(isActive: titlesColumn, showsTitle: columnTitleScrolledAway))
        // Keyed on the session, not just on appearing. On iPhone and iPad the re-login sheet is
        // presented *over* this screen, so a plain `.task` never re-runs after it is answered — and
        // the view model is `@State` in `MainTabView`, which survives the sheet too. Left
        // unkeyed, an account row loaded for the previous user stays on screen (and stays
        // tappable through to their detail) until the user happens to switch tabs.
        .task(id: signInGeneration) {
            diagnosticsCopied = false
            holdsUnreadableDrafts = needsRecovery
            await viewModel.loadIfStale(sessionGeneration: signInGeneration)
        }
        .sheet(isPresented: $showAppearanceSheet) {
            AppearancePickerSheet()
                .presentationDetents([.height(appearanceSheetHeight)])
                .presentationDragIndicator(.visible)
                .environment(loc)
                .environment(appearance)
        }
        .sheet(isPresented: $showThemeSheet) {
            ThemePickerSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environment(loc)
                .environment(themeStore)
        }
        .sheet(isPresented: $showLanguageSheet) {
            LanguagePickerSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environment(loc)
        }
        .alert(loc.format(.profile_disconnect_title, serverHost), isPresented: $isConfirmingDisconnect) {
            Button(loc[.common_cancel], role: .cancel) {}
            Button(loc[.profile_disconnect], role: .destructive) { onSignOut() }
        } message: {
            Text(loc[.profile_disconnect_body])
        }
    }

    /// On a wide iPad the cards are a centred column, and the bar's large title would sit far to
    /// their left: the title heads the column instead.
    private var titlesColumn: Bool {
        // A pane on an unfolded iPhone Duo is phone-width inside a regular-width window.
        selection == nil && profileTitlesColumn(isMac: DocsPlatform.isMac, sizeClass: horizontalSizeClass)
    }

    private var columnTitle: some View {
        Text(loc[.profile_title])
            .font(.largeTitle.bold())
            .foregroundStyle(theme.colors.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: - 1) User

    /// The handoff makes this row the way into the account detail; it used to be
    /// a static email line with nowhere to go.
    private var userSection: some View {
        ListSection(header: loc[.profile_user]) {
            pageRow(.account) {
                HStack(spacing: DocsSpacing.spaceSM) {
                    Avatar(name: accountDisplayName(viewModel.user) ?? "—", size: 48)
                    VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                        Text(accountDisplayName(viewModel.user) ?? "—")
                            .font(DocsFont.headline)
                            .foregroundStyle(theme.colors.textPrimary)
                        if let email = accountRowEmail(viewModel.user) {
                            Text(email)
                                .font(DocsFont.footnote)
                                .foregroundStyle(theme.colors.textSecondary)
                        }
                    }
                    Spacer(minLength: 0)
                    MaterialSymbol(.chevron_right, size: 18)
                        .foregroundStyle(theme.colors.textSecondary)
                }
                .padding(.vertical, DocsSpacing.spaceSM)
                .frame(minHeight: DocsSpacing.rowMinHeight)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("profile.account")
            // Enabled exactly when the detail screen has something to render, which is
            // `accountDisplayName` — the predicate `AccountScreen` itself branches on.
            // Asking `user == nil` instead lets an id-only response (no name, no email)
            // enable a row that pushes straight into "we have nothing", and since that
            // response is now *cached*, it would do so on every launch rather than once.
            // Offline is no longer the userless state: a cached profile makes this row
            // live with no network.
            // Beside its page it stays enabled: that page is already open, and has the way to retry.
            .disabled(selection == nil && accountDisplayName(viewModel.user) == nil)
        }
    }

    @ViewBuilder
    private func pageRow(_ route: ProfileRoute, @ViewBuilder label: () -> some View) -> some View {
        if let selection {
            let isSelected = selection.wrappedValue == route
            Button {
                selection.wrappedValue = route
            } label: {
                label()
            }
            .buttonStyle(.plain)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: DocsRadius.md)
                        .fill(theme.colors.brandFillSubtle)
                        .padding(.horizontal, -DocsSpacing.space2xs)
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            NavigationLink(value: route, label: label)
                .buttonStyle(.plain)
        }
    }

    // MARK: - Files

    /// The way into every attachment this device has cached. Always enabled: the
    /// list is read from disk, so it works offline, and an empty cache has its
    /// own empty state.
    ///
    /// When the draft store is holding blobs it could not decode, this section
    /// also offers the only production path to `recoverQuarantinedDrafts()`.
    /// The row is absent otherwise, so the action never appears when there is
    /// nothing to recover.
    private var filesSection: some View {
        ListSection(
            header: loc[.profile_files],
            footer: holdsUnreadableDrafts ? loc[.profile_recover_drafts_footer] : nil
        ) {
            pageRow(.attachments) {
                ListRow(icon: .download, title: loc[.profile_attachments], showsChevron: true)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("profile.attachments")
            // Unlike Attachments this list lives on the server, so offline it stays in place and
            // says why it cannot be opened — the same rule Options' Move follows.
            pageRow(.recentlyDeleted) {
                ListRow(
                    icon: .delete, title: loc[.profile_recently_deleted],
                    subtitle: isOfflineOrForced ? loc[.recently_deleted_offline_explanation] : nil,
                    showsChevron: !isOfflineOrForced
                )
                .contentShape(Rectangle())
            }
            .disabled(isOfflineOrForced)
            .accessibilityHint(isOfflineOrForced ? loc[.recently_deleted_offline_explanation] : "")
            .accessibilityIdentifier("profile.recentlyDeleted")
            if holdsUnreadableDrafts {
                ListRow(
                    icon: .history, title: loc[.profile_recover_drafts],
                    action: recoverDrafts
                )
                .accessibilityIdentifier("profile.recoverDrafts")
            }
        }
        .alert(
            loc[.profile_recover_drafts_title],
            isPresented: Binding(
                get: { recoverySucceeded != nil },
                set: { if !$0 { recoverySucceeded = nil } })
        ) {
            if offersSetAside {
                Button(loc[.profile_recover_drafts_set_aside], action: setAsideUnreadableReplicas)
            }
            Button(loc[.common_close]) { recoverySucceeded = nil }
        } message: {
            Text(
                loc[
                    recoverySucceeded == true
                        ? (recoveredBySettingAside
                            ? .profile_recover_drafts_set_aside_success : .profile_recover_drafts_success)
                        : offersSetAside ? .profile_recover_drafts_set_aside_message : .profile_recover_drafts_failure])
        }
    }

    /// Unreadable drafts, or native owner-marker data that is corrupt or lost
    /// while replicas exist (every document read-only until it is rebuilt).
    private var needsRecovery: Bool {
        guard let saveCoordinator else { return false }
        return saveCoordinator.hasUnreadableDrafts || saveCoordinator.needsOwnershipRepair
    }

    private func recoverDrafts() {
        guard let saveCoordinator else { return }
        let draftsRecovered = !saveCoordinator.hasUnreadableDrafts || saveCoordinator.recoverQuarantinedDrafts()
        // Rebuilds the marker from the scoped manifests on disk.
        let ownershipRepaired = !saveCoordinator.needsOwnershipRepair || saveCoordinator.repairReplicaOwnership()
        let succeeded = draftsRecovered && ownershipRepaired
        holdsUnreadableDrafts = needsRecovery
        recoveredBySettingAside = false
        offersSetAside = refreshOffersSetAside(succeeded: succeeded)
        recoverySucceeded = succeeded
    }

    /// The repair failed because a replica folder cannot be read; setting the
    /// unreadable folders aside (bytes kept) is the only way past it.
    /// Only while the draft store is readable, since the repair refuses otherwise.
    private func refreshOffersSetAside(succeeded: Bool) -> Bool {
        guard !succeeded, let saveCoordinator else { return false }
        return saveCoordinator.hasUnreadableReplicaFolders && !saveCoordinator.hasUnreadableDrafts
    }

    private func setAsideUnreadableReplicas() {
        guard let saveCoordinator else { return }
        let succeeded = saveCoordinator.setAsideUnreadableReplicasAndRepair()
        holdsUnreadableDrafts = needsRecovery
        recoveredBySettingAside = succeeded
        offersSetAside = refreshOffersSetAside(succeeded: succeeded)
        // After the alert's own dismissal, which clears the result.
        Task { recoverySucceeded = succeeded }
    }

    // MARK: - 2) Preferences

    /// The Mac shows the three choices as pop-up menus in place, not as sheets over Settings.
    @ViewBuilder
    private var macPopUpRows: some View {
        @Bindable var appearance = appearance
        @Bindable var themeStore = themeStore
        @Bindable var loc = loc
        ProfileTrailingRow(icon: .dark_mode, title: loc[.profile_appearance], mergesForAccessibility: false) {
            Picker(loc[.profile_appearance], selection: $appearance.selected) {
                ForEach(appearanceOptions(), id: \.self) { Text(loc[appearanceValueKey($0)]).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
        ProfileTrailingRow(icon: .contrast, title: loc[.profile_theme], mergesForAccessibility: false) {
            Picker(loc[.profile_theme], selection: $themeStore.selected) {
                ForEach(AppTheme.allCases, id: \.self) { Text(loc[themeValueKey($0)]).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
        .accessibilityIdentifier("profile.theme")
        ProfileTrailingRow(icon: .translate, title: loc[.profile_language], mergesForAccessibility: false) {
            Picker(loc[.profile_language], selection: $loc.language) {
                ForEach(AppLanguage.allCases) { Text($0.autonym).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
    }

    private var preferencesSection: some View {
        ListSection(header: loc[.profile_prefs]) {
            if DocsPlatform.isMac {
                macPopUpRows
            } else {
                ListRow(
                    icon: .dark_mode,
                    title: loc[.profile_appearance],
                    value: loc[appearanceValueKey(appearance.selected)],
                    showsChevron: true,
                    action: { showAppearanceSheet = true }
                )
                ListRow(
                    icon: .contrast,
                    title: loc[.profile_theme],
                    value: loc[themeValueKey(themeStore.selected)],
                    showsChevron: true,
                    action: { showThemeSheet = true }
                )
                .accessibilityIdentifier("profile.theme")
                ListRow(
                    icon: .translate,
                    title: loc[.profile_language],
                    value: loc.language.autonym,
                    showsChevron: true,
                    action: { showLanguageSheet = true }
                )
            }
            #if DEBUG
                ListRow(
                    icon: .content_copy,
                    title: loc[.profile_native_editor_diagnostics],
                    value: diagnosticsCopied ? loc[.toast_diagnostics_copied] : nil,
                    action: {
                        UIPasteboard.general.string = NativeEditorDiagnosticsStore.shared.sanitizedJSONString()
                        diagnosticsCopied = true
                    }
                )
                .accessibilityIdentifier("profile.nativeEditor.diagnostics")
            #endif
        }
    }

    // MARK: - Offline

    private var offlineSection: some View {
        ListSection(header: loc[.profile_offline], footer: loc[.profile_offline_footer]) {
            ProfileTrailingRow(icon: .cloud_off, title: loc[.profile_work_offline]) {
                Switch(
                    isOn: Binding(
                        get: { workOffline },
                        set: {
                            workOffline = $0
                            onWorkOfflineChanged?()
                        }))
            }
            if let offlineDownloader {
                OfflineDownloadRow(downloader: offlineDownloader)
            }
        }
    }

    // MARK: - 3) Server

    private var isOfflineOrForced: Bool { isOffline || workOffline }

    private var serverSection: some View {
        ListSection(
            header: loc[.profile_server],
            footer: loc[.profile_server_footer]
        ) {
            let row = profileServerRow(host: serverHost, isOffline: isOfflineOrForced)
            // Nothing to tap: see `profileServerRow` and the row below, which signs out.
            ProfileTrailingRow(icon: .dns, title: row.host) {
                Badge(text: loc[row.statusKey], tone: row.tone, dot: true)
            }
            if let serverVersion = viewModel.serverVersion {
                ListRow(icon: .deployed_code, title: loc[.profile_server_version], value: serverVersion)
            }
        }
    }

    // MARK: - 4) About

    private var aboutSection: some View {
        ListSection(header: loc[.profile_about]) {
            ListRow(title: loc[.profile_version], value: appVersion)
        }
    }

    // MARK: - 5) Sign out

    private var signOutSection: some View {
        ListSection {
            // Asks first, with the server row's alert: signing out removes this device's cached pages and files.
            ListRow(
                icon: .logout, title: loc[.profile_sign_out], isDestructive: true,
                action: { isConfirmingDisconnect = true })
        }
    }
}

/// What the Server section's row says — and it says it, nothing more.
///
/// The row is **information, not navigation**: it used to wear a chevron and ask "Disconnect
/// from …?" when tapped, which reads as a screen to open and then asks to sign you out. There
/// is nothing here to tap, because a model with no action cannot be given one by accident;
/// signing out has its own row, where it is expected.
struct ProfileServerRowModel: Equatable {
    let host: String
    let statusKey: L10nKey
    let tone: BadgeTone
}

func profileServerRow(host: String, isOffline: Bool) -> ProfileServerRowModel {
    ProfileServerRowModel(
        host: host, statusKey: isOffline ? .profile_offline : .profile_connected,
        tone: isOffline ? .neutral : .success)
}

/// Whether Profile's title heads its column instead of the navigation bar: regular-width iPad only.
/// The Mac shows this screen as the Settings sheet, narrower than the column.
func profileTitlesColumn(isMac: Bool, sizeClass: UserInterfaceSizeClass?) -> Bool {
    !isMac && sizeClass == .regular
}

/// The bar over a column that carries its own title: empty at the top, then the title once the
/// column's own has scrolled under it.
private struct ProfileColumnTitleBar: ViewModifier {
    let isActive: Bool
    let showsTitle: Bool
    @Environment(LocalizationStore.self) private var loc

    func body(content: Content) -> some View {
        if isActive {
            content
                .toolbarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Text(loc[.profile_title])
                            .font(DocsFont.headline)
                            .opacity(showsTitle ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                }
        } else {
            content
        }
    }
}

#Preview {
    ProfileScreen(
        viewModel: ProfileViewModel(client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)),
        serverHost: "docs.llun.dev",
        signInGeneration: 0,
        onSignOut: {}
    )
    .environment(LocalizationStore())
    .environment(AppearanceStore())
    .environment(ThemeStore())
}
