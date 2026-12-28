import SwiftUI

@main
struct SchriftApp: App {
    @State private var appearanceStore = AppearanceStore()
    @State private var themeStore = ThemeStore()
    @State private var localizationStore = LocalizationStore()
    @State private var connectivity = ConnectivityMonitor()
    /// The one session store per process, built here and handed to `RootView`. A store built in
    /// a view's initializer runs again whenever SwiftUI re-evaluates this body (a theme,
    /// appearance or language change) and restores the Keychain cookie snapshot over the live
    /// session's — the previous account's cookies under the new account's id.
    @State private var sessionStore: SessionStore

    init() {
        NativeMediaDropPaste.removeStagingRoot()
        removeVideoPreparationRoot()
        // Responses earlier builds cached through `URLSession.shared` (not account-scoped).
        URLCache.shared.removeAllCachedResponses()
        // Every launch, not only after the upgrade: the login web view caches pages on each sign-in,
        // and a cold login page costs nothing outside one. Its cookies stay.
        clearWebLoginCache()
        // Before anything reads the account: an unfinished re-login must not pair the new
        // account with the previous one's restored cookies.
        SessionStore.forgetAccountAfterUnconfirmedHandover()
        // Before the store is built: signed out, it forgets an address carrying credentials, and
        // the drafts below still belong to that server.
        let storedServer = SessionStore.storedServerURL().flatMap(siteOrigin(for:))
        // After the forget, so the restored cookies are never paired with an account learned
        // from an unconfirmed handover.
        let sessionStore = SessionStore.withAppStores()
        _sessionStore = State(initialValue: sessionStore)
        // Before any sign-in can name an account: work and bodies from earlier builds carry no
        // account, so they go to the one signed in now, and nobody's when none is known. Drafts
        // carry no server either: ownerless ones and the signed-in account's go to the one last
        // signed in to. Any other owned draft may have been written on another server: it waits
        // until its server next names that account (a confirmed sign-in, /users/me/ on Home or
        // Profile, or a repair while signed in). Cached bodies follow their account's unsent work on
        // that page to its server; the rest re-download, unless unsent work names them, which keeps
        // them for that sign-in.
        PendingDraftStore().assignOwnersToEarlierDrafts()
        PendingDraftStore(serverOrigin: storedServer).assignServersToEarlierDrafts()
        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder()
        DocumentContentCacheStore.moveEarlierBodiesIntoServerFolders()
        // Signed out at launch: nobody's login may linger in the web view, including one an
        // earlier build left at its sign-out (it kept those cookies) or an abandoned sign-in.
        if SessionStore.hasNoSignInMarker() {
            clearWebLoginSiteData(includingCookies: true)
            HTTPCookieStorage.shared.removeCookies(since: .distantPast)  // the login's copies
            // A clear the sign-out could not deliver (no watch in reach) was lost with that launch.
            WatchSyncService.shared.send(.cleared(at: Date()))
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(sessionStore: sessionStore)
                .environment(appearanceStore)
                .environment(themeStore)
                .environment(\.docsTheme, themeStore.selected)
                .tint(themeStore.selected.colors.textBrand)
                .preferredColorScheme(appearanceStore.selected.colorScheme)
                .environment(localizationStore)
                .environment(\.locale, localizationStore.locale)
                .environment(connectivity)
                .withoutMacButtonBezel()
        }
        .macMenuCommands(localizationStore)
    }
}

extension View {
    /// The Mac idiom draws a grey bezel behind every `.automatic` button, under the design
    /// system's own fills (DocsButton, icon buttons). Borderless is what iOS already resolves
    /// those buttons to, so iOS is untouched; buttons with an explicit style keep it.
    @ViewBuilder fileprivate func withoutMacButtonBezel() -> some View {
        #if targetEnvironment(macCatalyst)
            buttonStyle(.borderless)
        #else
            self
        #endif
    }
}
