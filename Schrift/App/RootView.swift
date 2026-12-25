import SwiftUI
import UIKit

/// Whether a reachability change should trigger a draft sync: only the false→true
/// (reconnect) edge, never a disconnect or a redundant true→true. Pure so the edge
/// is unit-testable without SwiftUI.
func shouldSyncOnReachabilityChange(wasReachable: Bool, isReachable: Bool) -> Bool {
    !wasReachable && isReachable
}

/// Whether a scene-phase change should trigger a draft sync: only when the app
/// becomes active (foreground), never on `.background`/`.inactive`.
func shouldSyncOnScenePhase(_ phase: ScenePhase) -> Bool {
    phase == .active
}

/// Runs the foreground catch-up on an active edge: replay pending drafts, then passively
/// reload Home if its freshness window has elapsed. Skips when signed out or offline.
@MainActor
func handleForegroundReturn(
    phase: ScenePhase,
    isSignedIn: @MainActor () -> Bool,
    homeViewModel: HomeViewModel
) async {
    guard shouldSyncOnScenePhase(phase), isSignedIn() else { return }
    await homeViewModel.syncPendingDrafts()
    guard isSignedIn(), !homeViewModel.availability.isOffline else { return }
    await homeViewModel.loadIfStale()
}

/// What a scene-phase change should do to live collaboration sockets. Only a
/// real `.background` closes them; `.inactive` is a transient blip (control
/// centre, an incoming-call banner) and must not tear down and immediately
/// rebuild every socket. Pure so it is unit-testable without SwiftUI.
enum CollaborationScenePhaseAction: Equatable { case resume, suspend, ignore }

func collaborationScenePhaseAction(_ phase: ScenePhase) -> CollaborationScenePhaseAction {
    switch phase {
    case .active: return .resume
    case .background: return .suspend
    case .inactive: return .ignore
    @unknown default: return .ignore
    }
}

/// Sends the watch snapshot once `drain` has handed the saves over and they have landed: the
/// person locks the phone right after typing, and the watch must get what they typed rather
/// than what was there before. A save that cannot land (offline) is
/// sent by `followContentCacheWrites` once a later retry lands.
///
/// A background assertion is held across the wait so the handover can finish
/// after they left the app, and it is ended on every path out of here. The
/// snapshot is built *after* the await, not before: signing out, or another
/// account signing in, can land while the drain runs, and one account's
/// documents must never reach the watch as another's.
@MainActor
@discardableResult
func sendWatchSnapshotWhenDrained(
    afterDraining drain: @MainActor () -> Task<Void, Never>,
    backgroundTasks: BackgroundTaskProvider,
    snapshot: @escaping @MainActor () -> WatchSnapshot?,
    send: @escaping @MainActor (WatchSnapshot) -> Void
) -> Task<Void, Never> {
    let token = backgroundTasks.begin("SchriftWatchSnapshot")
    // The assertion and the saves' hand-over start in this turn, before the app can be suspended.
    let drained = drain()
    return Task {
        defer { backgroundTasks.end(token) }
        await drained.value
        guard let snapshot = snapshot() else { return }
        send(snapshot)
    }
}

/// Calls `send` after every write to the content cache, until the task is cancelled. While the
/// app is active the writes of a typing run are coalesced (each snapshot reads every listed
/// document); in the background it sends at once, before the app can be suspended.
@MainActor
func followContentCacheWrites(
    of coordinator: DocumentSaveCoordinator, coalescing delay: Duration = .seconds(3),
    isActive: @escaping @MainActor () -> Bool, send: @escaping @MainActor () -> Void
) async {
    var waiting: Task<Void, Never>?
    defer { waiting?.cancel() }
    var seen = coordinator.contentCacheWrites
    for await writes in Observations({ coordinator.contentCacheWrites }) where writes != seen {
        seen = writes
        waiting?.cancel()
        guard isActive() else {
            send()
            continue
        }
        waiting = Task {
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { send() }
        }
    }
}

private struct AuthenticatedHomeContainer: View {
    @State private var viewModel: HomeViewModel
    @State private var collaboration: DocumentCollaborationManager
    @State private var attachments: AttachmentLoader
    @State private var images: ImageLoader
    @State private var posters: VideoPosterLoader
    /// Every native replica open in this server session, one per scope (PR08c).
    @State private var nativeSessions: NativeSessionRegistry
    /// Applies the checklist ticks the watch sent, then refreshes its snapshot.
    @State private var tickApplier: WatchTickApplier
    @State private var signOutTask: Task<Void, Never>?
    /// The Mac Settings sheet is on screen; the re-login sheet waits until it has gone.
    @State private var macSettingsOnScreen = false
    /// Whether this server is Docs 6+ — seeded from the cached capability, refreshed in `.task`.
    /// A confirmed pre-Docs 6 server replaces the whole signed-in shell with `UnsupportedServerView`.
    @State private var supportGate: ServerSupportGate
    let serverURL: URL
    let serverHost: String
    /// `siteOrigin(for: serverURL)` — the origin document images are gated
    /// against (see `imageLoadPolicy`). Threaded alongside `serverHost`.
    let serverOrigin: String
    let sessionStore: SessionStore
    let watchSync: WatchSyncService
    let onSignOut: () -> Void
    /// The shared client, kept so the launch task can re-ask `/config/` for the capability gate.
    private let client: DocsAPIClient

    @Environment(ConnectivityMonitor.self) private var connectivity
    @Environment(LocalizationStore.self) private var localization
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("schrift.workOffline") private var workOffline = false

    init(
        serverURL: URL, sessionStore: SessionStore, watchSync: WatchSyncService,
        connectivity: ConnectivityMonitor, onSignOut: @escaping () -> Void
    ) {
        // The one client every feature shares: its onSessionExpired hook is
        // what turns any real 401 into the re-login sheet below (idempotent —
        // concurrent 401s just re-set the same flag). Its onRequestFailure hook
        // records what the server said about every non-2xx, which the view model
        // below quotes — the same log object, or the detail never arrives.
        let origin = siteOrigin(for: serverURL) ?? ""
        let diagnostics = APIDiagnosticsLog()
        let client = DocsAPIClient(
            baseURL: serverURL.appendingPathComponent("api/v1.0/"),
            onSessionExpired: { startedAt in
                Task { @MainActor in sessionStore.noteSessionExpired(requestStartedAt: startedAt) }
            },
            onRequestFailure: { failure in diagnostics.record(failure) },
            onTransportOutcome: { outcome, startedAt in connectivity.report(outcome, startedAt: startedAt) },
            onServerConfig: { config in
                ServerConfigStore().remember(config, forServerOrigin: origin)
                // Every successful config fetch anywhere in the app also settles the
                // capability, so the two stores never disagree.
                ServerCapabilityStore().record(config, forServerOrigin: origin)
            }
        )
        // The app-scoped live-collaboration manager: it dials the native editor's socket and
        // holds our awareness. The dialed socket URL and cookies are always origin-derived.
        let collaborationManager = DocumentCollaborationManager(
            serverBaseURL: serverURL,
            cookieProvider: { HTTPCookieStorage.shared.cookies(for: serverURL) ?? [] },
            featureEnabled: { true },
            isOffline: { UserDefaults.standard.bool(forKey: "schrift.workOffline") },
            // Our awareness: display name + the avatar-palette colour, derived
            // here (App layer) so `Core` never reaches into the design system.
            localStateProvider: {
                guard let user = try? await client.currentUser() else { return nil }
                let name = user.displayName
                return LocalAwarenessState(name: name, color: avatarColorHexString(for: name))
            },
            socketFactory: URLSessionWebSocket.factory())
        let saveCoordinator = DocumentSaveCoordinator(
            client: client, serverOrigin: origin,
            isOnline: { [weak connectivity] in connectivity?.isReachable ?? true },
            // Not foregrounded until `.onAppear` reads the real scene phase, so a cold launch
            // in the background never arms a save retry.
            isForegrounded: false,
            diagnostics: diagnostics)
        // Native media uploads commit through a headless lease of the app's replicas (PR13b),
        // bound to the sign-in generation they started in.
        let nativeSessions = NativeSessionRegistry()
        saveCoordinator.nativeSessions = nativeSessions
        saveCoordinator.signInIsCurrent = { sessionStore.generationClock.isCurrent() }
        _nativeSessions = State(initialValue: nativeSessions)
        _tickApplier = State(
            initialValue: WatchTickApplier(coordinator: saveCoordinator, store: watchSync.pendingTicks))
        // A tick received from now on belongs to this server.
        watchSync.pendingTicks.setServerOrigin(origin)
        _viewModel = State(
            initialValue: HomeViewModel(
                client: client, saveCoordinator: saveCoordinator, serverOrigin: origin, diagnostics: diagnostics,
                availability: OnlineAvailability(connectivity: connectivity)))
        // Built once per authenticated server session (it needs the server origin +
        // cookies), and shared with the native editor through the environment.
        _collaboration = State(initialValue: collaborationManager)
        // App-scoped for the same reason the manager is: the same attachment can
        // be on screen in more than one place, and one owner is what gives
        // in-flight de-duplication and a single authority over the disk cache.
        let scopeProvider: @MainActor () -> ImageCacheScope? = {
            guard sessionStore.isAuthenticated, let namespace = sessionStore.imageCacheSessionID else { return nil }
            return ImageCacheScope(serverOrigin: origin, sessionID: namespace)
        }
        _attachments = State(initialValue: AttachmentLoader(client: client, serverOrigin: origin))
        _images = State(initialValue: ImageLoader(scopeProvider: scopeProvider))
        _posters = State(initialValue: VideoPosterLoader(scopeProvider: scopeProvider))
        // Reads the cached capability only — no write, so a re-evaluated `@State` initializer
        // cannot invalidate `@AppStorage` and loop the first scene.
        _supportGate = State(initialValue: ServerSupportGate(serverOrigin: origin))
        self.client = client
        self.serverURL = serverURL
        serverHost = serverURL.host ?? ""
        serverOrigin = origin
        self.sessionStore = sessionStore
        self.watchSync = watchSync
        self.onSignOut = onSignOut
    }

    var body: some View {
        Group {
            if supportGate.isBlocked {
                // A confirmed pre-Docs 6 server: the signed-in shell would only fail request by
                // request, so it is replaced outright. Sign out is the way back to Connect.
                UnsupportedServerView(onSignOut: signOut)
            } else {
                signedInContent
            }
        }
        .task {
            // Schrift supports only Docs 6+ servers. The cached capability already decided
            // whether the notice is up; re-ask in the background so a server upgraded (or
            // downgraded) since the last launch is noticed without a reinstall. A failed or
            // offline refresh proves nothing and leaves the cached answer alone.
            await supportGate.refresh {
                do {
                    return .success(try await client.serverConfig())
                } catch {
                    return .failure(error)
                }
            }
        }
    }

    /// The one sign-out, from the tabs and from the unsupported-server notice: drain pending
    /// native saves, close every replica, purge the leaving user's clean ones, then sign out.
    private func signOut() {
        guard signOutTask == nil else { return }
        // The watch must not keep the leaving account's documents.
        watchSync.send(.cleared(at: Date()))
        let expectedGeneration = sessionStore.signInGeneration
        let leavingUserID = SignedInUserStore().userID
        sessionStore.beginSignOut()
        signOutTask = Task { @MainActor in
            defer {
                signOutTask = nil
                sessionStore.endSignOut()
            }
            viewModel.saveCoordinator.cancelNativeSaveRetries()
            // Drain pending native saves, then close every replica before purging clean ones.
            await nativeSessions.drainAll().value
            await nativeSessions.closeAll().value
            guard sessionStore.signInGeneration == expectedGeneration, sessionStore.isAuthenticated else {
                return
            }
            viewModel.saveCoordinator.purgeCleanNativeReplicasOnSignOut(ownerUserID: leavingUserID)
            onSignOut()
        }
    }

    /// Hands the watch the lists Home renders, with whatever bodies the content
    /// cache already holds.
    private func sendWatchSnapshot() {
        guard let snapshot = watchSnapshot() else { return }
        watchSync.send(snapshot)
    }

    /// The snapshot as things are now, or nil when it must not be sent. Skipped while
    /// the account is unknown: a snapshot with no owner means "cleared", and launch
    /// must not wipe the watch before `/users/me/` names the account.
    /// Also skipped during sign-out (the clear is already on its way) and while the
    /// lists on screen are still another account's cache. Asked again after any
    /// await: the account can change while a drain runs.
    private func watchSnapshot() -> WatchSnapshot? {
        guard !sessionStore.isSigningOut, signOutTask == nil, let owner = SignedInUserStore().userID,
            viewModel.cache.recentDocumentsOwner() == owner
        else { return nil }
        let contentCache = DocumentContentCacheStore(serverOrigin: serverOrigin)
        return makeWatchSnapshot(
            pinned: viewModel.pinnedDocuments,
            recent: viewModel.recentDocuments,
            content: { contentCache.content(for: $0) },
            hasReplica: { viewModel.saveCoordinator.hasLocalReplica(documentID: $0) },
            ownerUserID: owner,
            now: Date()
        )
    }

    /// Background: hand every replica's debounced save over and wait for it to land first, so
    /// the watch is sent what was typed a moment before the app was locked, not the text before
    /// it.
    private func sendWatchSnapshotAfterSaveDrain() {
        sendWatchSnapshotWhenDrained(
            afterDraining: {
                let handedOver = nativeSessions.drainAll()
                let coordinator = viewModel.saveCoordinator
                return Task {
                    await handedOver.value
                    await coordinator.awaitSavesOnTheWire()
                }
            },
            backgroundTasks: .uiApplication,
            snapshot: watchSnapshot,
            send: watchSync.send)
    }

    private var signedInContent: some View {
        // One shell for iPhone and iPad (the Mac swaps the tab bar for sidebar sources inside
        // MainTabView). The size-class split lives inside the documents tab (list-and-detail on
        // a regular width, push on a compact one), so iPad keeps the tab bar and with it Search,
        // Shared, Profile and sign-out.
        MainTabView(
            viewModel: viewModel, serverHost: serverHost, serverOrigin: serverOrigin,
            // Answering the re-login sheet can change *which account* this is, and this
            // container is not rebuilt when it does — so the tabs are told, and the ones
            // holding account-scoped state re-read it. See `SessionStore.signInGeneration`.
            signInGeneration: sessionStore.signInGeneration,
            reauthenticationPending: sessionStore.presentsReauthenticationSheet,
            settingsOnScreen: $macSettingsOnScreen,
            onSignOut: signOut
        )
        .onChange(of: workOffline) { _, isOffline in
            viewModel.availability.preferencesChanged()
            if !isOffline { Task { await viewModel.saveCoordinator.syncPendingPins() } }
        }
        // The watch's copy follows the lists Home renders; the service skips an
        // unchanged snapshot.
        .onChange(of: viewModel.pinnedDocuments) { _, _ in sendWatchSnapshot() }
        .onChange(of: viewModel.recentDocuments) { _, _ in sendWatchSnapshot() }
        // A tick's save updated the content cache: hand the watch the new state
        // so its pending mark clears without waiting for another list change.
        .onChange(of: tickApplier.appliedCount) { _, _ in sendWatchSnapshot() }
        // A document's body landed in the content cache (a save, or a page just opened), so the
        // watch's copy of it is stale. Not `.onChange`: the save of what was typed just before
        // locking lands in the background, where SwiftUI need not update the view.
        .task(id: ObjectIdentifier(viewModel.saveCoordinator)) {
            await followContentCacheWrites(
                of: viewModel.saveCoordinator,
                isActive: { UIApplication.shared.applicationState == .active },
                send: sendWatchSnapshot)
        }
        // A dead session is first recovered out of sight: when the identity provider still
        // remembers the user, the OIDC round trip needs no input, and showing it as a sheet
        // was the login popup that flashed up and closed itself at launch. Only an attempt
        // that cannot finish alone escalates to the sheet below. See `SilentReauthenticationView`.
        .background {
            if sessionStore.isSilentlyReauthenticating {
                SilentReauthenticationView(
                    serverURL: serverURL, sessionStore: sessionStore, onAuthenticated: { reauthenticated() }
                )
                .id(sessionStore.reauthenticationAttempt)
            }
        }
        .sheet(
            isPresented: Binding(
                // Held while the Mac Settings sheet is still leaving: one sheet at a time.
                get: { sessionStore.presentsReauthenticationSheet && !macSettingsOnScreen },
                // Swipe-dismiss = cancel: keep showing cached data; the next
                // failing request re-presents the sheet.
                set: { if !$0 { sessionStore.cancelReauthentication() } }
            )
        ) {
            ReauthenticationSheetView(
                serverURL: serverURL,
                sessionStore: sessionStore,
                onAuthenticated: { reauthenticated() },
                onCancel: { sessionStore.cancelReauthentication() }
            )
            // A new attempt gets a fresh view model, whose attempt guard then matches.
            .id(sessionStore.reauthenticationAttempt)
            // The Mac can build a presentation's content once before any store set at the app's
            // root reaches it, and reading one then crashes. Every presentation hands its own over
            // (PresentationEnvironmentTests).
            .environment(localization)
        }
        // Auto-sync queued drafts when connectivity returns (false→true edge) and
        // when the app comes to the foreground. Launch is covered by the existing
        // `recoverDrafts()` from HomeViewModel.load(). The coordinator self-guards
        // against overlapping runs, so a foreground that coincides with a reconnect
        // is harmless. That coalescing covers the coordinator's half only: the identity
        // retry beside it is guarded on the answer being missing, which two simultaneous
        // triggers both see, so they can both ask — two from here, three if a pull-to-refresh
        // joins them, and latest-wins on the loads that follow. See
        // `refreshSignedInUserIfUnknown`.
        //
        // Two edges, deliberately split. The draft sync follows `appearsOffline`'s true→false: a
        // server answering again after transport failures (Wi-Fi gained internet, the plane
        // landed) is a reconnect too, though the path never went down — and a path false→true
        // also clears `appearsOffline`, so that one edge covers both and nothing syncs twice.
        // The live sockets follow the real path edge only: transport evidence says nothing
        // about whether a socket should be rebuilt.
        .onChange(of: connectivity.isReachable) { wasReachable, isReachable in
            if !isReachable { viewModel.saveCoordinator.cancelNativeSaveRetries(resetBackoff: false) }
            guard shouldSyncOnReachabilityChange(wasReachable: wasReachable, isReachable: isReachable) else { return }
            collaboration.reconnect()
        }
        .onAppear {
            viewModel.saveCoordinator.setForegrounded(scenePhase == .active)
        }
        .onChange(of: connectivity.appearsOffline) { wasOffline, isOffline in
            guard shouldSyncOnReachabilityChange(wasReachable: !wasOffline, isReachable: !isOffline) else { return }
            let homeViewModel = viewModel
            Task { await homeViewModel.syncPendingDrafts() }
            Task { await tickApplier.drain() }
        }
        .onChange(of: scenePhase) { _, phase in
            viewModel.saveCoordinator.setForegrounded(phase == .active)
            // The server may have rotated or extended its cookies since sign-in; snapshot them
            // before iOS can terminate the process, or the next launch restores stale ones and
            // its first request 401s on a session that was still alive.
            if phase == .background {
                sessionStore.refreshPersistedSessionCookies()
                // Hand every native replica's debounced save over, and only then
                // hand the watch the lists: the last chance to send them is also
                // the chance to send what was typed a second ago.
                sendWatchSnapshotAfterSaveDrain()
            }
            // Live sockets follow the scene: closed on real background, rebuilt on
            // return; a transient `.inactive` blip is ignored. (No-op while the
            // manager holds no sessions.)
            switch collaborationScenePhaseAction(phase) {
            case .resume: collaboration.resume()
            case .suspend: collaboration.suspend()
            case .ignore: break
            }
            guard shouldSyncOnScenePhase(phase), sessionStore.isAuthenticated, !sessionStore.isSigningOut else {
                return
            }
            let homeViewModel = viewModel
            let sessionStore = sessionStore
            Task {
                await handleForegroundReturn(
                    phase: phase,
                    isSignedIn: { sessionStore.isAuthenticated && !sessionStore.isSigningOut },
                    homeViewModel: homeViewModel)
            }
        }
        // The session under every screen may be another account's now: close
        // every replica; mounted native editors reopen on the same signal.
        .onChange(of: sessionStore.signInGeneration) { _, _ in
            viewModel.saveCoordinator.cancelNativeSaveRetries()
            nativeSessions.closeAll()
            NativeEditorDiagnosticsStore.shared.reset()
            // Nothing announces the previous account; `reauthenticated` learns the new one.
            collaboration.forgetLocalAwareness()
            // A re-login may be another account: the watch must not keep the old one's list.
            watchSync.send(.cleared(at: Date()))
        }
        .environment(collaboration)
        .environment(nativeSessions)
        .environment(attachments)
        .environment(images)
        .environment(posters)
        .task {
            // Learn our own presence identity, so a session announces us. The fetch
            // lives on the manager (its injected provider), not here — the view never
            // does networking directly. And remember who is signed in. Offline
            // document creation mints records carrying a non-optional `ownerUserID`,
            // and that id is only ever learned from `/users/me/` — so without
            // persisting it, launching in airplane mode (the point of the feature)
            // leaves nothing able to mint or list a local document. On the view model,
            // not here: a view does no networking or persistence of its own.
            async let awareness: Void = collaboration.refreshLocalAwareness()
            async let identity: Void = viewModel.refreshSignedInUser()
            _ = await (awareness, identity)
            // The lists may already be on screen unchanged (from the cache), so no
            // onChange would send them once the account is known.
            sendWatchSnapshot()
            // Ticks the watch sent while this container was not mounted (or the app
            // was woken in the background) are drained now, and each new one as it
            // arrives.
            let applier = tickApplier
            watchSync.onTick = { [weak applier] _ in Task { await applier?.drain() } }
            await applier.drain()
        }
    }

    /// After either re-login — the sheet or the silent one — has signed the session back in.
    private func reauthenticated() {
        let homeViewModel = viewModel
        Task {
            // A re-login can be answered by a *different* account, so re-learn who this
            // session belongs to before anything reads it. A stale id would list the
            // previous user's unsynced documents to the new one.
            await homeViewModel.refreshSignedInUser()
            // Awareness is account-specific and can include an email address as the
            // display name. Re-fetch it before any reauthenticated session is rebuilt.
            await collaboration.refreshLocalAwareness()
            await homeViewModel.saveCoordinator.syncPendingPins()
            // An edit parked under this account while another was signed in replays now.
            await homeViewModel.saveCoordinator.syncPendingDrafts()
            await homeViewModel.load()
            // A tick sent before the re-login is applied under the account that is
            // signed in now (the applier drops another account's).
            await tickApplier.drain()
            // The re-login sent a clear; the same account's lists may come back unchanged.
            sendWatchSnapshot()
        }
    }
}

struct RootView: View {
    @Environment(ConnectivityMonitor.self) private var connectivity
    /// The app's one store (`SchriftApp`), never one built here: this view's initializer runs
    /// again whenever the app's body re-evaluates, and a fresh store restores the Keychain
    /// cookie snapshot over the live session's.
    @State private var sessionStore: SessionStore
    @State private var recentServers = RecentServersStore()
    private let watchSync = WatchSyncService.shared

    init(sessionStore: SessionStore) {
        _sessionStore = State(initialValue: sessionStore)
    }

    var body: some View {
        if sessionStore.isAuthenticated, let serverURL = sessionStore.serverURL {
            AuthenticatedHomeContainer(
                serverURL: serverURL,
                sessionStore: sessionStore,
                watchSync: watchSync,
                connectivity: connectivity,
                onSignOut: {
                    // Full document bodies must not survive sign-out on disk: every
                    // account's folder goes. The metadata caches (DocumentCacheStore's
                    // document lists and DocumentChildrenCacheStore's sub-page lists) stay,
                    // and unsaved drafts (PendingDraftStore) stay with their account, shown
                    // again only when it signs back in.
                    DocumentContentCacheStore(serverOrigin: nil).removeAll()
                    // Downloaded attachment bytes are document content too, and
                    // are re-downloadable, so they go with the session for the
                    // same reason.
                    AttachmentCacheStore().removeAll()
                    ImageCacheStore().removeAll()
                    NativeMediaDropPaste.removeStagingRoot()
                    // "Continue reading" positions are per-account reading history (they name
                    // blocks of documents only that account could open), not unsynced work.
                    ReadingPositionStore().removeAll()
                    // "Hide completed" is the same kind of per-account reading history.
                    HideCompletedStore().removeAll()
                    // The split view's remembered document is the same kind of history: it
                    // names a document only that account could open.
                    LastOpenedDocumentStore().removeAll()
                    // …and the next account's launch restores its own document.
                    LastOpenedDocumentRestorer.resetAfterSignOut()
                    // The account id goes with the session. Pending-create records
                    // deliberately survive — for a document that exists nowhere else the
                    // record and its draft are the only copies — and what keeps that safe is
                    // the record's own `ownerUserID` being compared against whoever signs in
                    // next, which requires this to answer nil until the server says otherwise.
                    SignedInUserStore().clear()
                    // Ticks the watch sent for this account go with it.
                    watchSync.pendingTicks.removeAll()
                    watchSync.pendingTicks.setServerOrigin(nil)
                    // Again, now that nothing can send this account's lists: a snapshot
                    // that slipped in after the first clear is superseded.
                    watchSync.send(.cleared(at: Date()))
                    // The Profile screen's offline copy of the account goes with it: it is
                    // re-fetchable server data whose only use is naming the session that
                    // just ended.
                    CurrentUserCacheStore().clear()
                    NativeEditorDiagnosticsStore.shared.reset()
                    try? sessionStore.signOut()
                })
        } else {
            ConnectView(viewModel: ConnectViewModel(sessionStore: sessionStore, recentServers: recentServers))
        }
    }
}

#Preview {
    RootView(sessionStore: SessionStore())
        .environment(LocalizationStore())
        .environment(AppearanceStore())
        .environment(ThemeStore())
        .environment(ConnectivityMonitor())
}
