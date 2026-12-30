import Foundation
import Observation
import UIKit

/// Why the native surface has no document to show. The native route owns the
/// screen for these: there is no other editor to fall back to.
enum NativeOpenUnavailable: Equatable, Sendable {
    /// The config or raw-state fetch failed: a network error, a 4xx/5xx, or a
    /// throw anywhere in the fetch task.
    case openFailed
    /// The fetched bytes do not decode, apply without retained structs, or project.
    case unreadableState
    /// The replica could not be created or restored on this device.
    case seedFailed
    /// Offline or unreachable, with no replica and no cached copy on this device.
    case offlineNeverOpened
    /// The server answered 404/403 about the page and nothing unsent named it: its caches and
    /// clean replica are gone, and the banner says it is no longer available
    /// (`EditorViewModel.recordNativeUnavailableError`), as the classic editor's did.
    case noLongerAvailable
}

/// Why a page the native editor cannot write is shown read-only.
enum NativeReadOnlyReason: Equatable, Sendable {
    /// Offline or unreachable with a cached body and no native replica: the cached text is
    /// read-only until the device is back online.
    case offlineCached
    /// The document's deletion is queued; its cached body is read-only and the banner offers Undo.
    case pendingDelete
}

/// Reads the native-editor flag at each open. A selected route never changes
/// while the document is open.
///
/// A document named by the durable owner marker is different: it is restored
/// from its replica regardless of the flag or connectivity. Missing or corrupt
/// marker data is read-only too, because ownership is unknown rather than absent.
///
/// With the native editor on, a signed-in Docs 6 user with `abilities.update` types
/// into a durable replica: an owned one is restored offline-first and the
/// fetched server state is integrated into it; an unowned, fully projectable
/// document with no local classic work is seeded into a new replica (which
/// writes the marker). Anything else keeps PR01's read-only view.
///
/// A failed fetch, an unreadable fetched state or a failed seed shows
/// `.unavailable` with Retry on the native surface. A page with pending local
/// work or a cached body shows it read-only instead.
@MainActor @Observable
final class NativeEditorOpen {
    enum Route {
        case loading
        case native(NativeEditorSession)
        /// A server document with waiting classic edits (classic draft, queued classic save,
        /// or checkpointed create) being opened. Rendered read-only
        /// inside the native shell until the edits sync or are resolved/discarded.
        case waitingClassicEdits
        /// The marker says native owns this document, but its replica is
        /// missing or unreadable. Show the preserved read-only explanation.
        case preservedUnavailable
        /// The native surface owns the route but has no document to show: a
        /// failed fetch, an unreadable fetched state, a failed seed, or a page
        /// never opened on this device. Shows a native error/empty state.
        case unavailable(NativeOpenUnavailable)
        /// The page cannot be written here: its cached body is shown read-only.
        case readOnly(NativeReadOnlyReason)

        var isNativeActive: Bool {
            switch self {
            case .loading, .native, .waitingClassicEdits, .preservedUnavailable, .unavailable, .readOnly:
                return true
            }
        }
    }
    private(set) var route: Route {
        didSet {
            // Wherever an open lands other than "no longer available", this open's own refusal
            // banner goes. Only that one: a banner a conflict or deletion raised stays until the
            // server puts content back (`.state` below).
            switch route {
            case .loading, .unavailable(.noLongerAvailable): break
            case .native, .waitingClassicEdits, .preservedUnavailable, .unavailable, .readOnly:
                guard showsRefusalBanner else { break }
                showsRefusalBanner = false
                activeViewModel?.markAvailableAgain()
            }
        }
    }
    /// Set when `showNoLongerAvailable` raised the banner, so only that banner is cleared by a later landing.
    private var showsRefusalBanner = false
    /// True while a `.native` session is currently mounted on screen.
    var isNativeSessionRoute: Bool {
        if case .native = route { return true }
        return false
    }
    /// True while a waiting-classic drain or manual Retry is actively running.
    private(set) var isWaitingClassicSyncing = false
    /// Explains why editing is unavailable when `route` cannot enter Edit mode.
    private(set) var editUnavailableReason: NativeEditUnavailableReason?
    private(set) var isOpen = false
    private var lastIsOffline = false
    /// The open's `abilities.update`, another input of that gate.
    private var canUpdate = false
    /// The row's `abilities.update` passed to `open`, used to recompute unavailable reasons on refresh.
    private var rowCanUpdate = false
    /// Whether `abilities.mention` is granted for this open document session.
    private(set) var canMention = false
    private var rowCanMention = false
    /// Bumped by every open and close (including the close a sign-in change
    /// forces), so an awaited fetch, restore or save result is dropped once
    /// the open that asked for it is gone.
    private var generation = 0
    private struct ServerAbilityAnswer: Sendable {
        let writer: Bool?
        let mention: Bool?
        let title: String?
        let updatedAt: Date?
        var link: ServerLink?
    }
    struct ServerLink: Equatable, Sendable {
        let reach: LinkReach
        let role: LinkRole
    }
    /// The page's link access as the server gave it at the open. The row the page was opened from
    /// can be older: Back returns to the row it left, and a subpage is in no list.
    private(set) var serverLink: ServerLink?
    private struct FirstOpenStepTimings: Sendable {
        var serverConfigMs: Double?
        var documentStateMs: Double?
        var documentStateBytes: Int = 0

        func record(sessionSeq: UInt64) {
            let store = NativeEditorDiagnosticsStore.shared
            guard sessionSeq != 0, store.isCollecting else { return }
            if let serverConfigMs {
                store.recordDuration(.openServerConfig, durationMs: serverConfigMs, sessionSeq: sessionSeq)
            }
            if let documentStateMs {
                store.recordDuration(
                    .openDocumentState, durationMs: documentStateMs, sessionSeq: sessionSeq,
                    byteCount: documentStateBytes)
            }
        }
    }
    private enum OpenResult: Sendable {
        /// The page cannot open natively: pending delete, waiting classic work (an unsent
        /// local page included), a cached body, or nothing at all.
        case pendingWork
        /// Waiting classic edits arrived mid-fetch.
        case waitingClassicEdits
        case unavailable(NativeOpenUnavailable)
        /// A collaboration-route 404/403 Django confirmed (`djangoConfirmsRefusal`), with nothing
        /// unsent naming the page when it was asked. Nothing is purged until the consumer's checks.
        case refused(diagnosticsMarker: Int?)
        /// `ability`: the server's `abilities.update` and `abilities.mention` (nil: not asked, or no answer).
        case state(
            Data, config: ServerConfig, ability: ServerAbilityAnswer?, timings: FirstOpenStepTimings,
            saveMarker: DocumentSaveCoordinator.SaveMarker)
    }
    private var pendingOpen: AsyncStream<OpenResult>.Continuation?
    /// The reopen, reconnect and deferred offline-cache refresh work `NativeEditorOpen`
    /// starts outside its `.task`; close cancels all of them.
    private var reopenTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var offlineCacheRefreshTask: Task<Void, Never>?
    private var waitingDrainTask: Task<Void, Never>?
    private var waitingWorkTask: Task<Void, Never>?
    /// The last native session's close: the next open waits for it (the
    /// registry also serializes each scope's replica lifecycle, PR08c).
    private var closing: Task<Void, Never>?
    /// Tests: the replica sessions this route restores run these hooks.
    private let replicaHooks: DocumentReplicaSession.Hooks
    /// Where replicas are opened (PR08c): `EditorView` hands in the app's
    /// shared one before opening; tests keep this private one.
    @ObservationIgnored var registry = NativeSessionRegistry()
    /// Dials the native live socket (PR09a); `EditorView` hands in the app's
    /// manager. Without one (tests, previews) no socket is opened.
    @ObservationIgnored var collaboration: DocumentCollaborationManager?
    @ObservationIgnored private weak var activeViewModel: EditorViewModel?
    @ObservationIgnored private var pendingOpenStartNs: UInt64?

    init(replicaHooks: DocumentReplicaSession.Hooks = .init()) {
        self.replicaHooks = replicaHooks
        self.route = .loading
    }

    /// `canUpdate` is the document's `abilities.update`; missing metadata
    /// fails closed to the read-only view.
    func open(
        viewModel: EditorViewModel, isOffline: Bool, canUpdate: Bool = false, canMention: Bool = false,
        allowCachedClassicFallback: Bool = true
    ) async {
        // A repeated call while visible must not swap a focused editor. Close
        // establishes the next safe open or reopen boundary.
        guard !isOpen else { return }
        pendingOpenStartNs =
            NativeEditorDiagnosticsStore.shared.isCollecting ? DispatchTime.now().uptimeNanoseconds : nil
        isOpen = true
        lastIsOffline = isOffline
        activeViewModel = viewModel
        self.canUpdate = false
        self.rowCanUpdate = canUpdate
        self.canMention = false
        self.rowCanMention = canMention
        editUnavailableReason = nil
        switch route {
        case .loading, .native, .waitingClassicEdits, .preservedUnavailable, .unavailable, .readOnly:
            route = .loading
        }
        offlineCacheRefreshTask?.cancel()
        offlineCacheRefreshTask = nil
        pendingOpen?.finish()
        generation += 1
        let request = generation
        let initialAvailabilityOffline = viewModel.availability.isOffline
        if let closing {
            await closing.value
            guard generation == request, !Task.isCancelled else { return }
        }
        // Re-read connectivity after awaiting `closing` so a reconnect while `.loading`
        // updates `lastIsOffline`, starts waiting-classic drain, and feeds later reopens.
        if viewModel.availability.isOffline != initialAvailabilityOffline {
            lastIsOffline = viewModel.availability.isOffline
        }
        let isOffline = lastIsOffline
        // The account this open acts for, rechecked after every await with the
        // generation: a sign-out or account switch while a fetch is pending must
        // never seed, show or integrate into another account's replica.
        let account = viewModel.signedInUser.userID
        // Ownership is checked before any network and regardless of the flag.
        // A native-owned document is restored from its durable replica, or
        // shown read-only when that replica cannot be read. The coordinator's
        // store is the one its classic/live refusal reads.
        let coordinator = viewModel.saveCoordinator
        // A page created on this device before the native editor was on is still a classic draft.
        // Converting it here, synchronously, is what makes an immediate offline open land on
        // the native route below rather than the classic editor. Not while another screen has
        // the page open: it may be a classic editor mid-edit.
        let otherScreens =
            coordinator.openEditorCount(documentID: viewModel.documentID)
            - (viewModel.isRegisteredOpenEditor ? 1 : 0)
        if otherScreens <= 0 {
            coordinator.convertUnsentClassicCreate(documentID: viewModel.documentID)
        }
        switch coordinator.nativeOwnership(documentID: viewModel.documentID) {
        case .unreadable:
            viewModel.seedNativeMetadataIfNeeded(includeLocalDrafts: false)
            viewModel.setOpenEditorWritable(true)
            editUnavailableReason = .preservedUnavailable
            route = .preservedUnavailable
            return
        case .owned(let scope):
            // Another account's unsynced replica is never shown to this one.
            guard scope.ownerUserID == account else {
                viewModel.seedNativeMetadataIfNeeded(includeLocalDrafts: false)
                viewModel.setOpenEditorWritable(true)
                editUnavailableReason = .preservedUnavailable
                route = .preservedUnavailable
                return
            }
            viewModel.seedNativeMetadataIfNeeded()
            let restored: NativeEditorSession?
            do {
                restored = try await registry.open(store: coordinator.replicaStore, scope: scope, hooks: replicaHooks)
            } catch {
                guard generation == request else { return }
                viewModel.setOpenEditorWritable(true)
                editUnavailableReason = .preservedUnavailable
                route = .preservedUnavailable
                return
            }
            // The restore ran off the main actor: drop it if this open is gone
            // or the account changed meanwhile.
            guard !Task.isCancelled, generation == request, viewModel.signedInUser.userID == account else {
                restored?.close()
                return
            }
            if let session = restored {
                coordinator.recordReplicaOpened(scope: scope)
                if canUpdate, session.canType, mayType(viewModel) {
                    // Typing starts from the row at once; an online open's
                    // integration asks the server and downgrades a reader.
                    self.canUpdate = true
                    self.canMention = canMention && !viewModel.isLocalDocument
                    editUnavailableReason = nil
                    installTyping(session, scope: scope, viewModel: viewModel)
                } else {
                    editUnavailableReason = unavailableReason(
                        for: session, viewModel: viewModel, hasEditAccess: canUpdate, hasAccount: account != nil)
                }
                viewModel.setOpenEditorWritable(true)
                if let openStart = pendingOpenStartNs { session.markOpenStarted(openStart) }
                route = .native(session)
                // Offline-first: the replica is on screen before any request.
                await integrateServerState(
                    into: session, scope: scope, viewModel: viewModel, request: request, isOffline: isOffline)
                return
            }
            // A marker with no replica: a crash between marking and the first
            // manifest. With the native editor on, clear it when nothing unsynced exists
            // anywhere and take the unowned route, which re-seeds from the server
            // when typing is possible. Otherwise it stays read-only.
            guard coordinator.clearNativeOwnership(scope: scope) else {
                viewModel.setOpenEditorWritable(true)
                editUnavailableReason = .preservedUnavailable
                route = .preservedUnavailable
                return
            }
        case .none:
            break
        }
        if hasWaitingClassicEdits(viewModel) {
            showWaitingClassicEdits(viewModel: viewModel, isOffline: isOffline, request: request)
            return
        }
        guard canOpen(viewModel, isOffline: isOffline) else {
            // Offline or unreachable with nothing on this device is the one
            // pending-work gate the native surface answers itself: there is no
            // cached copy to read, so it says so and offers Retry.
            if offlineNeverOpened(
                viewModel, isOffline: isOffline, allowCachedClassicFallback: allowCachedClassicFallback)
            {
                showUnavailable(.offlineNeverOpened, viewModel: viewModel)
            } else {
                showPendingWork(viewModel: viewModel, isOffline: isOffline, request: request)
            }
            return
        }
        // A task-group race waits for cancelled children before returning. A
        // shared config read may not cooperate, so use a one-result stream and
        // cancel both owned tasks without holding the cache behind it.
        let (results, continuation) = AsyncStream<OpenResult>.makeStream(bufferingPolicy: .bufferingOldest(1))
        pendingOpen = continuation
        let fetch = Task { @MainActor [weak self] in
            defer { continuation.finish() }
            do {
                guard !Task.isCancelled else { return }
                var timings = FirstOpenStepTimings()
                // A stored answer that proves Docs 6 already decides what this open asks it —
                // the route and the org — so the state request goes out now and `/config/` is
                // refreshed beside it. With nothing stored, or a stored answer that proves
                // nothing, the open waits for the server's own answer.
                let stored = viewModel.saveCoordinator.cachedServerConfig()
                let storedDecides = stored?.usesCollaborationYDocServer == true
                let refresh = storedDecides ? Self.refreshServerConfigBesideOpen(viewModel: viewModel) : nil
                let configStartNs =
                    NativeEditorDiagnosticsStore.shared.isCollecting ? DispatchTime.now().uptimeNanoseconds : nil
                var config: ServerConfig
                if storedDecides, let stored {
                    config = stored
                } else {
                    config = try await viewModel.client.serverConfig()
                    if let configStartNs, NativeEditorDiagnosticsStore.shared.isCollecting {
                        timings.serverConfigMs =
                            Double(DispatchTime.now().uptimeNanoseconds &- configStartNs) / 1_000_000.0
                    }
                    viewModel.saveCoordinator.noteServerConfig(config)
                }
                guard let self, !Task.isCancelled,
                    self.isCurrent(request: request, viewModel: viewModel, account: account)
                else { return }
                // A server without Docs 6 has no native state to fetch: the native
                // surface owns the screen and says so, never the cached read-only arm.
                guard config.usesCollaborationYDocServer else {
                    continuation.yield(.unavailable(.openFailed))
                    return
                }
                guard !self.availabilityMoved(viewModel, isOffline: isOffline) else { return }
                // Pending local work arrived while the fetch was in flight.
                guard self.canOpen(viewModel, isOffline: isOffline) else {
                    continuation.yield(.pendingWork)
                    return
                }
                // Asked beside the state, inside the same fetch.
                let saveMarker = viewModel.saveCoordinator.saveMarker(documentID: viewModel.documentID)
                var stateStartNs =
                    NativeEditorDiagnosticsStore.shared.isCollecting ? DispatchTime.now().uptimeNanoseconds : nil
                async let ability = Self.serverAbility(viewModel, asking: canUpdate)
                let diagnosticsMarker = viewModel.diagnostics?.marker()
                // A cookie handover moves the sign-in before the cookies: a refusal sent with
                // another login's cookies says nothing about this account's page.
                let signIn = viewModel.saveCoordinator.signInIsCurrent?()
                var state = Data()
                // The collaboration server answers any org, and an org nobody writes is an empty
                // page: an empty page fetched on the stored answer waits for the server's own
                // answer and, when the org moved, is asked again there — through the same refusal
                // handling. A refresh that fails leaves the stored answer's page.
                var confirmOrg = refresh
                while true {
                    do {
                        state = try await DocsAPIClient.refusalRead(signIn: signIn) {
                            try await viewModel.client.collaborationYDocState(
                                documentID: viewModel.documentID, org: config.collaborationOrg)
                        }
                    } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
                        // The collaboration server's answer, once Django confirms it is about this
                        // page. The consumer closes the page after its own currency checks.
                        if !Task.isCancelled, signIn?() != false,
                            self.isCurrent(request: request, viewModel: viewModel, account: account),
                            !self.availabilityMoved(viewModel, isOffline: isOffline),
                            viewModel.mayForgetPageAfterRefusal(),
                            await Self.djangoConfirmsRefusal(viewModel, signIn: signIn)
                        {
                            continuation.yield(.refused(diagnosticsMarker: diagnosticsMarker))
                            return
                        }
                        throw error
                    }
                    guard state.isEmpty, let pending = confirmOrg else { break }
                    confirmOrg = nil
                    guard let fresh = await pending.value, !Task.isCancelled,
                        fresh.collaborationOrg != config.collaborationOrg || !fresh.usesCollaborationYDocServer
                    else { break }
                    config = fresh
                    guard fresh.usesCollaborationYDocServer else {
                        continuation.yield(.unavailable(.openFailed))
                        return
                    }
                    if NativeEditorDiagnosticsStore.shared.isCollecting {
                        stateStartNs = DispatchTime.now().uptimeNanoseconds
                    }
                }
                let answer = await ability
                if let stateStartNs, NativeEditorDiagnosticsStore.shared.isCollecting {
                    timings.documentStateMs =
                        Double(DispatchTime.now().uptimeNanoseconds &- stateStartNs) / 1_000_000.0
                    timings.documentStateBytes = state.count
                }
                guard !Task.isCancelled,
                    self.isCurrent(request: request, viewModel: viewModel, account: account)
                else { return }
                guard !self.availabilityMoved(viewModel, isOffline: isOffline) else { return }
                // Pending local work arrived while the fetch was in flight.
                guard self.canOpen(viewModel, isOffline: isOffline) else {
                    continuation.yield(.pendingWork)
                    return
                }
                continuation.yield(
                    .state(state, config: config, ability: answer, timings: timings, saveMarker: saveMarker))
            } catch {
                // Pending local work that arrived mid-fetch never gets hidden behind an open error.
                if let self, self.hasWaitingClassicEdits(viewModel) {
                    continuation.yield(.waitingClassicEdits)
                } else {
                    let pending = self.map { !$0.canOpenIgnoringConnectivity(viewModel) } ?? false
                    continuation.yield(pending ? .pendingWork : .unavailable(.openFailed))
                }
            }
        }
        defer {
            fetch.cancel()
            continuation.finish()
            if generation == request { pendingOpen = nil }
        }
        var iterator = results.makeAsyncIterator()
        let next = await iterator.next()
        guard !Task.isCancelled, generation == request else { return }
        guard let result = next else {
            settleWithoutAnswer(
                request: request, viewModel: viewModel, account: account, isOffline: isOffline,
                allowCachedClassicFallback: allowCachedClassicFallback)
            return
        }
        switch result {
        case .state(let state, let config, let ability, let timings, let saveMarker):
            // A superseded open (generation, account or availability moved)
            // leaves the route to the newer open; it never selects a pending-work route.
            guard isCurrent(request: request, viewModel: viewModel, account: account) else { return }
            guard !availabilityMoved(viewModel, isOffline: isOffline) else {
                settleWithoutAnswer(
                    request: request, viewModel: viewModel, account: account, isOffline: isOffline,
                    allowCachedClassicFallback: allowCachedClassicFallback)
                return
            }
            // Pending local work arrived while the fetch was in flight.
            guard canOpenIgnoringConnectivity(viewModel) else {
                showPendingWork(viewModel: viewModel, isOffline: isOffline, request: request)
                return
            }
            await activateFetchedState(
                state: state, config: config, ability: ability, timings: timings, saveMarker: saveMarker,
                viewModel: viewModel, request: request, account: account, canUpdate: canUpdate)
            if isCurrent(request: request, viewModel: viewModel, account: account),
                case .native(let session) = route
            {
                // The server put the page back: any earlier 404/403 banner goes.
                viewModel.markAvailableAgain()
                startOfflineCacheRefresh(viewModel: viewModel, request: request, account: account, session: session)
            }
        case .waitingClassicEdits:
            guard isCurrent(request: request, viewModel: viewModel, account: account) else { return }
            showWaitingClassicEdits(viewModel: viewModel, isOffline: isOffline, request: request)
        case .pendingWork:
            guard isCurrent(request: request, viewModel: viewModel, account: account) else { return }
            showPendingWork(viewModel: viewModel, isOffline: isOffline, request: request)
        case .unavailable(let reason):
            // A superseded open leaves the route to the newer one; an answer that
            // arrived after availability moved is settled from the device.
            guard isCurrent(request: request, viewModel: viewModel, account: account) else { return }
            guard !availabilityMoved(viewModel, isOffline: isOffline) else {
                settleWithoutAnswer(
                    request: request, viewModel: viewModel, account: account, isOffline: isOffline,
                    allowCachedClassicFallback: allowCachedClassicFallback)
                return
            }
            showUnavailable(reason, viewModel: viewModel)
        case .refused(let diagnosticsMarker):
            guard isCurrent(request: request, viewModel: viewModel, account: account) else { return }
            guard !availabilityMoved(viewModel, isOffline: isOffline) else {
                settleWithoutAnswer(
                    request: request, viewModel: viewModel, account: account, isOffline: isOffline,
                    allowCachedClassicFallback: allowCachedClassicFallback)
                return
            }
            // Unsent work or an unreadable store that arrived meanwhile keeps everything, and the
            // screen is the one a refusal with that work always showed.
            guard viewModel.mayForgetPageAfterRefusal() else {
                if hasWaitingClassicEdits(viewModel) {
                    showWaitingClassicEdits(viewModel: viewModel, isOffline: isOffline, request: request)
                } else if !canOpenIgnoringConnectivity(viewModel) {
                    showPendingWork(viewModel: viewModel, isOffline: isOffline, request: request)
                } else {
                    showUnavailable(.openFailed, viewModel: viewModel)
                }
                return
            }
            showNoLongerAvailable(viewModel: viewModel, diagnosticsMarker: diagnosticsMarker)
        }
    }

    private func activateFetchedState(
        state: Data, config: ServerConfig, ability: ServerAbilityAnswer?,
        timings: FirstOpenStepTimings? = nil, saveMarker: DocumentSaveCoordinator.SaveMarker? = nil,
        viewModel: EditorViewModel, request: Int, account: UUID?, canUpdate: Bool
    ) async {
        let inspection: DocumentReplicaSession.Inspection
        do {
            inspection = try await NativeEditorSession.projection(
                state: state, interlinkingOrigin: viewModel.client.serverOrigin)
        } catch {
            guard generation == request else { return }
            showUnavailable(.unreadableState, viewModel: viewModel)
            return
        }
        guard !Task.isCancelled, generation == request, viewModel.signedInUser.userID == account else { return }
        // Every fetched native open with an account and scope gets a durable
        // replica (read-only when the user is a reader or the document cannot be
        // typed) so it restores offline next time. Not while `mayType` is false: a
        // marker would make the live or classic writer that holds the document
        // refuse its own saves.
        let scope = account.map {
            ReplicaScope(
                serverOrigin: viewModel.client.serverOrigin, ownerUserID: $0, org: config.collaborationOrg,
                documentID: viewModel.documentID)
        }
        // A writer answer lifts a remembered denial on every route (review R2), the unowned one
        // included: the next headless commit and the live gate may trust the server again.
        if ability?.writer == true, let scope { viewModel.saveCoordinator.clearNativeReader(scope) }
        // And a reader answer is remembered, as `becomeReader` does: the row may still say writer.
        if ability?.writer == false, let scope { viewModel.saveCoordinator.noteNativeReader(scope) }
        // A denial a headless media commit learned (review Z2d) is a reader answer here too.
        let denied = scope.map { viewModel.saveCoordinator.isNativeReader($0) } ?? false
        let verified = canUpdate && ability?.writer != false && !denied
        self.canUpdate = verified
        if let link = ability?.link { serverLink = link }
        guard let account, let scope, mayType(viewModel) else {
            // Only a read-only landing shows an inspected surface: a writable one seeds a
            // replica below, and that replica's own surface is the one text view it builds.
            let session = NativeEditorSession.readOnly(inspection)
            self.canMention = false
            editUnavailableReason = unavailableReason(
                for: session, viewModel: viewModel, hasEditAccess: verified, hasAccount: account != nil)
            viewModel.seedNativeMetadataIfNeeded()
            if let saveMarker, !viewModel.saveCoordinator.mayPredateSave(saveMarker) {
                viewModel.applyNativeOpenMetadata(serverTitle: ability?.title, serverUpdatedAt: ability?.updatedAt)
            }
            viewModel.setOpenEditorWritable(true)
            if let openStart = pendingOpenStartNs { session.markOpenStarted(openStart) }
            timings?.record(sessionSeq: session.sessionSeq)
            route = .native(session)
            return
        }
        let writable = verified && inspection.canType
        let seeded = await seedReplica(
            state: state, scope: scope, viewModel: viewModel, request: request, account: account,
            writable: writable)
        guard let seeded else { return }
        viewModel.seedNativeMetadataIfNeeded()
        if case .native = seeded, let saveMarker, !viewModel.saveCoordinator.mayPredateSave(saveMarker) {
            viewModel.applyNativeOpenMetadata(serverTitle: ability?.title, serverUpdatedAt: ability?.updatedAt)
        }
        viewModel.setOpenEditorWritable(true)
        switch seeded {
        case .native(let restoredSession):
            if let openStart = pendingOpenStartNs { restoredSession.markOpenStarted(openStart) }
            timings?.record(sessionSeq: restoredSession.sessionSeq)
            editUnavailableReason =
                writable
                ? nil
                : unavailableReason(
                    for: restoredSession, viewModel: viewModel, hasEditAccess: verified, hasAccount: true)
        case .preservedUnavailable:
            editUnavailableReason = .preservedUnavailable
        case .loading, .waitingClassicEdits, .unavailable, .readOnly:
            editUnavailableReason = nil
        }
        route = seeded
        if case .native(let restoredSession) = seeded, writable {
            self.canMention = (ability?.mention ?? rowCanMention) && !viewModel.isLocalDocument
            startLive(restoredSession, scope: scope, config: config, viewModel: viewModel, writer: ability?.writer)
        } else {
            self.canMention = false
        }
    }

    /// Keeps the stored `/config/` answer current beside an open that already had one proving
    /// Docs 6: that answer decided this open, so nothing waits for the refresh.
    ///
    /// An org the server no longer uses answers with an empty page, so the open waits for this
    /// answer only when the state it fetched is empty.
    private static func refreshServerConfigBesideOpen(viewModel: EditorViewModel) -> Task<ServerConfig?, Never> {
        let client = viewModel.client
        let coordinator = viewModel.saveCoordinator
        return Task { @MainActor in
            guard let config = try? await client.serverConfig() else { return nil }
            coordinator.noteServerConfig(config)
            return config
        }
    }

    /// Refreshes the classic offline cache off the first-open critical path. Owned by
    /// `NativeEditorOpen` and cancelled on close or supersede; records `openOfflineCacheRefresh`
    /// under the opened session once it finishes while collecting.
    private func startOfflineCacheRefresh(
        viewModel: EditorViewModel, request: Int, account: UUID?, session: NativeEditorSession
    ) {
        offlineCacheRefreshTask?.cancel()
        let sessionSeq = session.sessionSeq
        offlineCacheRefreshTask = Task { @MainActor [weak self, weak viewModel, weak session] in
            defer {
                if let self, !Task.isCancelled, self.generation == request {
                    self.offlineCacheRefreshTask = nil
                }
            }
            guard let self, let viewModel, let session, !Task.isCancelled, !session.isClosed,
                self.isCurrent(request: request, viewModel: viewModel, account: account)
            else { return }
            let cacheStartNs =
                NativeEditorDiagnosticsStore.shared.isCollecting ? DispatchTime.now().uptimeNanoseconds : nil
            _ = try? await viewModel.refreshOfflineCacheForNativeReader(
                isCurrent: { [weak self, weak viewModel, weak session] in
                    guard let self, let viewModel, let session, !Task.isCancelled, !session.isClosed else {
                        return false
                    }
                    return self.isCurrent(request: request, viewModel: viewModel, account: account)
                },
                hasUnsavedNativeWork: { [weak self, weak viewModel, weak session] in
                    guard let self, let viewModel, let session else { return true }
                    return self.hasUnsavedNativeWork(session: session, viewModel: viewModel)
                },
                onRefused: { [weak self, weak viewModel, weak session] marker, signIn in
                    guard let self, let viewModel, let session else { return }
                    await self.closeRefusedPage(
                        session: session, viewModel: viewModel, diagnosticsMarker: marker, signIn: signIn)
                })
            guard !Task.isCancelled, !session.isClosed,
                self.isCurrent(request: request, viewModel: viewModel, account: account)
            else { return }
            if let cacheStartNs, sessionSeq != 0, NativeEditorDiagnosticsStore.shared.isCollecting {
                let durationMs = Double(DispatchTime.now().uptimeNanoseconds &- cacheStartNs) / 1_000_000.0
                NativeEditorDiagnosticsStore.shared.recordDuration(
                    .openOfflineCacheRefresh, durationMs: durationMs, sessionSeq: sessionSeq)
            }
        }
    }

    private func hasUnsavedNativeWork(session: NativeEditorSession, viewModel: EditorViewModel) -> Bool {
        if session.hasPendingSave { return true }
        guard let scope = session.scope else { return false }
        return (try? viewModel.saveCoordinator.replicaStore.manifest(for: scope))?.outbox.isEmpty != true
    }

    /// A 404/403 about the page while `session` is on screen, read under `signIn`. While the page is
    /// online and nothing unsent names it — no unsettled typing in it or a surface it opened, no
    /// pending title edit, no media being prepared, nothing `hasUnsavedNativeWork` or
    /// `mayForgetPageAfterRefusal` sees, and a replica `mayRemoveCleanNativeReplica` would remove
    /// (unreadable provisional text is unsent) that no other surface holds — Django is asked
    /// (`djangoConfirmsRefusal`); once it confirms and the input settled, all looked at again, the
    /// session closes, its clean replica and owner marker go (`removeCleanNativeReplica`, which
    /// re-checks under the store's lock), and the screen says it is no longer available, which
    /// purges its caches. Otherwise nothing changes and it returns false.
    @discardableResult
    private func closeRefusedPage(
        session: NativeEditorSession, viewModel: EditorViewModel, diagnosticsMarker: Int?,
        signIn: (@Sendable () -> Bool)?
    ) async -> Bool {
        let coordinator = viewModel.saveCoordinator
        func mayClose() -> Bool {
            guard case .native(let current) = route, current === session, !session.isClosed,
                // Work Offline or a lost path while the refusal is looked at: the device decides.
                !viewModel.availability.showsOfflineStatus,
                !session.hasUnsettledInput, !viewModel.hasPendingNativeTitleEdit,
                session.mediaUploads?.preparing.isEmpty != false,
                viewModel.mayForgetPageAfterRefusal(
                    hasUnsentNativeWork: hasUnsavedNativeWork(session: session, viewModel: viewModel))
            else { return false }
            guard let scope = session.scope else { return true }
            return registry.surfaces(of: scope).allSatisfy { $0 === session }
                && coordinator.mayRemoveCleanNativeReplica(scope: scope)
        }
        // Django is asked only when the page could be forgotten. Held keys and a resolving
        // composition reach the journal first; then look again.
        guard mayClose(), await Self.djangoConfirmsRefusal(viewModel, signIn: signIn), mayClose(),
            await session.settle(), mayClose()
        else { return false }
        let (canUpdate, canMention, isOffline) = (rowCanUpdate, rowCanMention, lastIsOffline)
        close()
        let request = generation
        if let closing { await closing.value }
        // Navigated away or reopened meanwhile: that open decides the screen and the replica.
        guard generation == request else { return true }
        // Unsent work, a sign-in change (`loadedSessionIsCurrent`) or going offline while it closed,
        // or something claiming the replica: it opens again as it was.
        if !viewModel.mayForgetPageAfterRefusal() || viewModel.availability.showsOfflineStatus
            || session.scope.map({ !coordinator.removeCleanNativeReplica(scope: $0) }) == true
        {
            reopen(viewModel: viewModel, isOffline: isOffline, canUpdate: canUpdate, canMention: canMention)
            return true
        }
        isOpen = true
        activeViewModel = viewModel
        (rowCanUpdate, rowCanMention, lastIsOffline) = (canUpdate, canMention, isOffline)
        showNoLongerAvailable(viewModel: viewModel, diagnosticsMarker: diagnosticsMarker)
        return true
    }

    /// Reconnect: merge the fetched raw state into the open durable owner.
    func refresh(viewModel: EditorViewModel, isOffline: Bool) async {
        guard isOpen, case .native(let session) = route else { return }
        guard let scope = session.scope else {
            let scope = viewModel.signedInUser.userID.flatMap { account in
                viewModel.saveCoordinator.serverConfigStore.config(
                    forServerOrigin: viewModel.client.serverOrigin
                ).map { config in
                    ReplicaScope(
                        serverOrigin: viewModel.client.serverOrigin, ownerUserID: account,
                        org: config.collaborationOrg, documentID: viewModel.documentID)
                }
            }
            let denied = scope.map { viewModel.saveCoordinator.isNativeReader($0) } ?? false
            recomputeUnavailableReason(for: session, viewModel: viewModel, hasEditAccess: rowCanUpdate && !denied)
            return
        }
        await integrateServerState(
            into: session, scope: scope, viewModel: viewModel, request: generation, isOffline: isOffline)
    }

    /// A sign-in change: close, then open again in a task the next close cancels.
    func reopen(viewModel: EditorViewModel, isOffline: Bool, canUpdate: Bool, canMention: Bool = false) {
        close()
        reopenTask = Task { [weak self] in
            await self?.open(viewModel: viewModel, isOffline: isOffline, canUpdate: canUpdate, canMention: canMention)
        }
    }

    /// The server put an old version back. A page open for typing merges it in, keeping its cursor;
    /// one that is only shown is read again, and one that was closed meanwhile (an undo's answer can
    /// come after that) stays closed.
    func showRestoredVersion(viewModel: EditorViewModel, isOffline: Bool) {
        guard isOpen else { return }
        if case .native(let session) = route, session.scope != nil {
            refreshInBackground(viewModel: viewModel, isOffline: isOffline)
        } else {
            reopen(
                viewModel: viewModel, isOffline: isOffline, canUpdate: rowCanUpdate, canMention: rowCanMention)
        }
    }

    /// Coming back online: a cached read-only page or the retryable error reopens natively.
    /// Called from `EditorView`'s connectivity and reachability observers; a no-op on any other
    /// route, so the two observers cannot double-open.
    func reopenWhenOnline(viewModel: EditorViewModel, isOffline: Bool) {
        guard !isOffline, !viewModel.availability.showsOfflineStatus else { return }
        switch route {
        case .readOnly(.offlineCached), .unavailable:
            let canUpdate = rowCanUpdate
            let canMention = rowCanMention
            close()
            reopenTask = Task { [weak self] in
                await self?.open(
                    viewModel: viewModel, isOffline: false, canUpdate: canUpdate, canMention: canMention)
            }
        case .loading, .native, .waitingClassicEdits, .preservedUnavailable, .readOnly:
            break
        }
    }

    /// Reconnect, in a task close cancels; a newer reconnect replaces it.
    func refreshInBackground(viewModel: EditorViewModel, isOffline: Bool) {
        offlineCacheRefreshTask?.cancel()
        offlineCacheRefreshTask = nil
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in await self?.refresh(viewModel: viewModel, isOffline: isOffline) }
    }

    /// Background or an explicit tap: hand any debounced save over now.
    func flushPendingSave() {
        guard case .native(let session) = route else { return }
        session.flushPendingSave()
    }

    /// Schedule the native replica save after a title edit, if the active native surface is writable.
    func scheduleTitleSave() {
        guard case .native(let session) = route, session.input != nil else { return }
        session.scheduleTitleSave()
    }

    /// Updates the document title in native mode and schedules the debounced replica save.
    func updateTitle(_ text: String, viewModel: EditorViewModel) {
        guard case .native(let session) = route, session.input != nil else { return }
        viewModel.updateNativeTitle(text) { [weak self] in
            self?.scheduleTitleSave()
        }
    }

    /// The status tap. Never the classic `saveNow`: its fallback is a Markdown
    /// enqueue the owner marker refuses.
    func saveNow(viewModel: EditorViewModel) {
        guard case .native(let session) = route else { return }
        session.flushPendingSave()
        let coordinator = viewModel.saveCoordinator
        let documentID = viewModel.documentID
        guard coordinator.pendingSave(documentID: documentID) == nil,
            coordinator.storedDraft(documentID: documentID)?.replica != nil
        else { return }
        switch coordinator.state(for: documentID) {
        case .failed, .pendingSync: coordinator.retryReplicaDraft(documentID: documentID)
        case .idle, .saving, .saved: break
        }
    }

    /// Native "Keep my version" conflict resolution: flushes any debounced title/body edit into
    /// the held replica draft, then releases the conflict hold and pushes via
    /// `DocumentSaveCoordinator.resolveConflictKeepingLocal`.
    func resolveConflictKeepingMine(viewModel: EditorViewModel) {
        let coordinator = viewModel.saveCoordinator
        let documentID = viewModel.documentID
        guard let conflict = coordinator.conflict(for: documentID) else { return }
        if case .native(let session) = route, session.input != nil {
            if viewModel.hasPendingNativeTitleEdit { session.scheduleTitleSave() }
            session.flushPendingSave()
        }
        guard
            coordinator.pendingSave(documentID: documentID) != nil
                || coordinator.storedDraft(documentID: documentID) != nil
        else {
            coordinator.clearResolvedConflict(documentID: documentID)
            return
        }
        viewModel.advanceNativeBaselineAfterConflict(serverUpdatedAt: conflict.serverUpdatedAt)
        coordinator.resolveConflictKeepingLocal(documentID: documentID)
        // A classic draft parked behind a queued photo stays held after clearing the conflict
        // until the shared pass uploads and rewrites the placeholder.
        if case .waitingClassicEdits = route,
            !lastIsOffline, !viewModel.availability.showsOfflineStatus,
            !viewModel.isWaitingClassicFailed, viewModel.visibleNativeSyncConflict == nil
        {
            startWaitingClassicDrain(viewModel: viewModel, request: generation)
        }
    }

    /// Native "Keep the server version" conflict resolution: fetches the authoritative server state
    /// first (so offline/4xx/5xx failures leave local replica, draft, and conflict untouched),
    /// then closes the open replica session, discards local replica/draft/conflict, updates
    /// title/cache metadata, and reopens cleanly on the server Yjs state (or shows the retryable error).
    func resolveConflictKeepingServer(
        viewModel: EditorViewModel, isOffline: Bool, canUpdate: Bool, canMention: Bool = false
    ) async {
        let coordinator = viewModel.saveCoordinator
        let documentID = viewModel.documentID
        guard viewModel.visibleNativeSyncConflict != nil else { return }
        let ownership = coordinator.nativeOwnership(documentID: documentID)
        if case .unreadable = ownership { return }
        if let ownerScope = ownership.scope
            ?? coordinator.storedDraft(documentID: documentID)?.replica?.scope
            ?? coordinator.pendingSave(documentID: documentID)?.replicaRequest?.reference.scope,
            ownerScope.ownerUserID != viewModel.signedInUser.userID
        {
            return
        }
        if case .native(let session) = route, session.input != nil {
            if viewModel.hasPendingNativeTitleEdit { session.scheduleTitleSave() }
            session.flushPendingSave()
        }
        viewModel.clearError()
        guard !viewModel.isLocalDocument else { return }
        let diagnosticsMarker = viewModel.diagnostics?.marker()
        let saveMarker = coordinator.saveMarker(documentID: documentID)
        let titleAtChoice = viewModel.title
        let discardedDraft = coordinator.storedDraft(documentID: documentID)
        let discardedSave = coordinator.pendingSave(documentID: documentID)
        let scope = coordinator.nativeOwnership(documentID: documentID).scope ?? discardedDraft?.replica?.scope
        let revisionAtChoice = try? scope.flatMap { try coordinator.replicaStore.manifest(for: $0)?.revision }
        let requestGeneration = generation
        // Bound to the sign-in it is sent under, as the fresh open's reads are.
        let signIn = coordinator.signInIsCurrent?()
        do {
            let config = try await viewModel.client.serverConfig()
            let fetched = try await DocsAPIClient.refusalRead(signIn: signIn) {
                try await viewModel.client.formattedContent(documentID: documentID)
            }
            let (formatted, leafNesting) = await viewModel.recoveringLeafNestingForNative(fetched)
            let resolvedState: (state: Data, ability: ServerAbilityAnswer?)?
            if config.usesCollaborationYDocServer {
                async let ability = Self.serverAbility(viewModel, asking: canUpdate)
                let state = try await DocsAPIClient.refusalRead(signIn: signIn) {
                    try await viewModel.client.collaborationYDocState(
                        documentID: documentID, org: config.collaborationOrg)
                }
                resolvedState = (state, await ability)
            } else {
                resolvedState = nil
            }
            // Prove the fetched bytes install before anything is discarded: the
            // discard clears the marker, checkpoint, journal and outbox, so a
            // state that cannot be restored would leave the document stuck
            // read-only with the local version already gone. It runs before the
            // currency and local-work guards below, so they hold after its await.
            if let resolvedState {
                let origin = viewModel.client.serverOrigin
                do {
                    // Off the main actor: decode, apply and project are the same
                    // work a fresh restore does.
                    try await Task.detached {
                        try DocumentReplicaSession.validateInstallable(
                            state: resolvedState.state, interlinkingOrigin: origin)
                    }.value
                } catch {
                    guard !Task.isCancelled, generation == requestGeneration else { return }
                    viewModel.recordNativeRefreshError(after: diagnosticsMarker)
                    return
                }
            }
            guard !Task.isCancelled, generation == requestGeneration else { return }
            guard !coordinator.mayPredateSave(saveMarker) else {
                viewModel.recordNativeRefreshError(after: diagnosticsMarker)
                return
            }
            let currentHasPendingSave: Bool =
                if case .native(let session) = route { session.hasPendingSave } else { false }
            let currentRevision = try? scope.flatMap { try coordinator.replicaStore.manifest(for: $0)?.revision }
            guard !viewModel.hasPendingNativeTitleEdit,
                viewModel.title == titleAtChoice,
                !currentHasPendingSave,
                coordinator.pendingSave(documentID: documentID) == discardedSave,
                coordinator.storedDraft(documentID: documentID) == discardedDraft,
                currentRevision == revisionAtChoice
            else { return }
            close()
            if let closing {
                await closing.value
                guard !Task.isCancelled else { return }
            }
            guard coordinator.resolveConflictKeepingServer(documentID: documentID) else {
                viewModel.recordNativeDiscardError(after: diagnosticsMarker)
                await open(viewModel: viewModel, isOffline: isOffline, canUpdate: canUpdate, canMention: canMention)
                return
            }
            if let resolvedState {
                let account = viewModel.signedInUser.userID
                viewModel.applyResolvedServerMetadataForNative(
                    formatted: formatted, leafNesting: leafNesting)
                isOpen = true
                generation += 1
                self.rowCanUpdate = canUpdate
                self.rowCanMention = canMention
                await activateFetchedState(
                    state: resolvedState.state, config: config, ability: resolvedState.ability,
                    viewModel: viewModel, request: generation, account: account, canUpdate: canUpdate)
                await viewModel.loadChildren()
            } else {
                viewModel.applyResolvedServerMetadataForNative(
                    formatted: formatted, leafNesting: leafNesting)
                isOpen = true
                showUnavailable(.openFailed, viewModel: viewModel)
                await viewModel.loadChildren()
            }
        } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
            guard generation == requestGeneration else { return }
            // A 404/403 from the collaboration route or `formatted-content` is not evidence on its
            // own (an expired session, a proxy, a missing route or a transient access recompute can
            // answer it). Only Django's own JSON 403/404 confirms the page is gone; otherwise this
            // is a failed fetch: the conflict, the local text and the caches stay, retryably.
            guard signIn?() != false else { return }
            let confirmed = await Self.djangoConfirmsRefusal(viewModel, signIn: signIn)
            guard generation == requestGeneration else { return }
            guard confirmed else {
                // A handover that started while Django was asked changes nothing either.
                guard signIn?() != false else { return }
                viewModel.recordNativeRefreshError(after: diagnosticsMarker)
                return
            }
            viewModel.recordNativeUnavailableError(after: diagnosticsMarker)
        } catch {
            guard generation == requestGeneration else { return }
            // A handover during the fetch (`refusalRead` throws `CancellationError`) changes nothing.
            guard signIn?() != false else { return }
            viewModel.recordNativeRefreshError(after: diagnosticsMarker)
        }
    }

    /// Creates the replica (marker first, so a crash leaves a marker without a
    /// replica that the next open re-seeds), records its access time, runs clean
    /// LRU eviction if over the cap, restores it, and installs typing only when
    /// `writable` is true. Nil when the open went away during the restore.
    private func seedReplica(
        state: Data, scope: ReplicaScope, viewModel: EditorViewModel, request: Int, account: UUID,
        writable: Bool
    ) async -> Route? {
        let coordinator = viewModel.saveCoordinator
        do {
            _ = try coordinator.replicaStore.create(for: scope, checkpoint: state)
            coordinator.recordReplicaOpened(scope: scope)
            coordinator.evictCleanNativeReplicasIfNeeded(keepingScopes: registry.busyScopes.union([scope]))
            let restored = try await registry.open(store: coordinator.replicaStore, scope: scope, hooks: replicaHooks)
            guard !Task.isCancelled, generation == request, viewModel.signedInUser.userID == account else {
                restored?.close()
                return nil
            }
            guard let session = restored else { return .preservedUnavailable }
            if writable {
                installTyping(session, scope: scope, viewModel: viewModel)
            }
            return .native(session)
        } catch ReplicaStoreError.alreadyExists, ReplicaStoreError.corrupt, ReplicaStoreError.quarantined,
            ReplicaStoreError.unsupportedFormat
        {
            // A replica is already on disk for this scope, whatever the marker
            // says: never open the classic writer over it.
            return .preservedUnavailable
        } catch {
            // Without a marker there is no classic owner to fall back to: the
            // native surface reports the failure and offers Retry.
            return coordinator.nativeOwnership(documentID: scope.documentID) == .none
                ? .unavailable(.seedFailed) : .preservedUnavailable
        }
    }

    /// Every persisted command schedules a debounced save through the
    /// coordinator's replica path, at the classic autosave cadence. The
    /// scope's journal and scheduler are shared by its surfaces (PR08c).
    private func installTyping(_ session: NativeEditorSession, scope: ReplicaScope, viewModel: EditorViewModel) {
        let coordinator = viewModel.saveCoordinator
        let adapter = ReplicaSaveAdapter(store: coordinator.replicaStore, scope: scope)
        let documentID = scope.documentID
        let contentCache = viewModel.contentCache
        let signedInUser = viewModel.signedInUser
        let listTitle = viewModel.title
        let registry = self.registry
        let enqueue: () throws -> Bool = { [weak viewModel] in
            guard signedInUser.userID != nil else { return false }
            let cached = contentCache.content(for: documentID)
            let draft = coordinator.storedDraft(documentID: documentID)
            let inputs =
                viewModel?.nativeEnqueueInputs(
                    cached: cached, draft: draft, fallbackTitle: listTitle)
                ?? (
                    title: draft?.pendingTitle
                        ?? coordinator.knownServerTitle(documentID: documentID)
                        ?? cached?.title
                        ?? draft?.title
                        ?? listTitle,
                    baseline: draft?.baseline
                        ?? cached.map {
                            DraftBaseline(
                                serverUpdatedAt: $0.serverUpdatedAt, markdown: $0.markdown, title: $0.title)
                        },
                    titleEdited: draft?.pendingTitle != nil
                )
            try coordinator.enqueueReplica(
                adapter: adapter, title: inputs.title, baseline: inputs.baseline,
                titleEdited: inputs.titleEdited)
            viewModel?.markNativeTitleEnqueued(title: inputs.title)
            return true
        }
        let scheduler = registry.scheduler(for: scope) { [weak viewModel] in
            NativeReplicaSaveScheduler(
                interval: viewModel?.autosaveInterval ?? .seconds(10),
                enqueue: enqueue,
                onFailure: { [weak registry] error in
                    for surface in registry?.surfaces(of: scope) ?? [] { surface.freezeAuthoring() }
                    coordinator.noteReplicaCaptureFailure(documentID: documentID, error: error)
                })
        }
        // The append runs on the replica session; the save is scheduled only on
        // the journaled result, and the live socket gets the bytes only after
        // the append succeeded (journal before publication).
        registry.installJournal(adapter, for: scope)
        session.enableTyping(persist: nil, scheduler: scheduler)
        session.titleEnqueue = enqueue
        session.setExpectedWritable(registry.isWritable(scope))
        // Edits an earlier process journaled but never handed over (it ended
        // inside the debounce) have no draft, so no replay pass knows them.
        if coordinator.pendingSave(documentID: documentID) == nil,
            (try? coordinator.replicaStore.manifest(for: scope))?.outbox.isEmpty == false
        {
            scheduler.schedule()
        }
        // A native upload held back while nothing could write the document may land now.
        coordinator.replayNativeAttachments(scope: scope)
    }

    /// Reconnect and open both merge the server's raw state into the same
    /// durable owner; a converted response is never installed over it.
    private func integrateServerState(
        into session: NativeEditorSession, scope: ReplicaScope, viewModel: EditorViewModel, request: Int,
        isOffline: Bool
    ) async {
        offlineCacheRefreshTask?.cancel()
        offlineCacheRefreshTask = nil
        let isCurrent = { [weak self] in
            !Task.isCancelled && self?.generation == request && !session.isClosed
                && viewModel.signedInUser.userID == scope.ownerUserID
        }
        let cachedEditAccess = rowCanUpdate && !viewModel.saveCoordinator.isNativeReader(scope)
        guard !isOffline, !viewModel.availability.showsOfflineStatus, !viewModel.isLocalDocument,
            !viewModel.saveCoordinator.hasCheckpointedCreate(forServerID: scope.documentID)
        else {
            if isCurrent() {
                recomputeUnavailableReason(for: session, viewModel: viewModel, hasEditAccess: cachedEditAccess)
            }
            return
        }
        do {
            let config = try await viewModel.client.serverConfig()
            viewModel.saveCoordinator.noteServerConfig(config)
            guard isCurrent(), config.usesCollaborationYDocServer, config.collaborationOrg == scope.org else {
                if isCurrent() {
                    recomputeUnavailableReason(for: session, viewModel: viewModel, hasEditAccess: cachedEditAccess)
                }
                return
            }
            let diagnosticsMarker = viewModel.diagnostics?.marker()
            // Bound to the sign-in it is sent under, as the fresh open's read is.
            let signIn = viewModel.saveCoordinator.signInIsCurrent?()
            let state: Data
            do {
                state = try await DocsAPIClient.refusalRead(signIn: signIn) {
                    try await viewModel.client.collaborationYDocState(documentID: scope.documentID, org: scope.org)
                }
            } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
                if isCurrent(), signIn?() != false,
                    await closeRefusedPage(
                        session: session, viewModel: viewModel, diagnosticsMarker: diagnosticsMarker, signIn: signIn)
                {
                    return
                }
                throw error
            }
            guard isCurrent() else { return }
            try await session.integrateServerState(state)
            guard isCurrent() else { return }
            let askAbility = canUpdate || (session.input == nil && rowCanUpdate)
            let ability = askAbility ? await Self.serverAbility(viewModel) : nil
            guard isCurrent() else { return }
            if let link = ability?.link { serverLink = link }
            if ability?.writer == false {
                // The row was stale: every surface of the scope stops writing
                // (a key typed meanwhile becomes a recovery entry) and no socket opens.
                becomeReader(scope, coordinator: viewModel.saveCoordinator)
            } else if ability?.writer == true {
                // The server says writer: an earlier remembered denial no longer holds.
                viewModel.saveCoordinator.clearNativeReader(scope)
                if session.input != nil, let serverMention = ability?.mention {
                    self.canMention = serverMention && !viewModel.isLocalDocument
                }
            } else if viewModel.saveCoordinator.isNativeReader(scope) {
                // No answer and a headless media commit's denial stands (review Z2d): this open
                // is a reader too, so nothing dials a socket for it. It recovers on reopen.
                becomeReader(scope, coordinator: viewModel.saveCoordinator)
            }
            let verifiedEditAccess =
                rowCanUpdate && ability?.writer != false && !viewModel.saveCoordinator.isNativeReader(scope)
            recomputeUnavailableReason(for: session, viewModel: viewModel, hasEditAccess: verifiedEditAccess)
            startLive(session, scope: scope, config: config, viewModel: viewModel, writer: ability?.writer)
            // Refreshes the server title native saves send.
            _ = try await viewModel.refreshOfflineCacheForNativeReader(
                isCurrent: isCurrent,
                hasUnsavedNativeWork: { [weak self] in
                    guard let self else { return true }
                    return self.hasUnsavedNativeWork(session: session, viewModel: viewModel)
                },
                onRefused: { [weak self] marker, signIn in
                    await self?.closeRefusedPage(
                        session: session, viewModel: viewModel, diagnosticsMarker: marker, signIn: signIn)
                })
        } catch {
            // Offline-first: the restored replica stays on screen. A disk
            // failure inside the integration has already frozen authoring.
            if isCurrent() {
                recomputeUnavailableReason(for: session, viewModel: viewModel, hasEditAccess: cachedEditAccess)
            }
        }
    }

    /// Whether the server says this account may only read the document. The
    /// navigation row can be stale (an account switch reuses the screen; a
    /// cached row predates a permission change), so online opens ask. Only an
    /// explicit reader answer counts: a failed request (offline, a 5xx, a
    /// timeout, a captive portal) keeps the row, and the server still
    /// refuses a real reader's save. A row that says reader is never asked.
    private static func serverSaysReader(_ viewModel: EditorViewModel, asking: Bool) async -> Bool {
        await serverAbility(viewModel, asking: asking)?.writer == false
    }

    /// A collaboration-route 404/403 may be an expired session, a proxy, a missing route or a
    /// transient ancestor-access recompute (a bare 403 is no evidence the page is gone). Only
    /// Django's own JSON 403 or 404 for `documents/{id}/`, asked once under the same sign-in,
    /// confirms it; any other outcome, a non-JSON 403/404 included, is no answer.
    private static func djangoConfirmsRefusal(
        _ viewModel: EditorViewModel, signIn: (@Sendable () -> Bool)?
    ) async -> Bool {
        do {
            _ = try await DocsAPIClient.refusalRead(signIn: signIn) {
                try await viewModel.client.document(documentID: viewModel.documentID)
            }
            return false
        } catch {
            return DocumentAbilityAnswer.classify(error) == .reader && signIn?() != false
        }
    }

    /// `serverAbility`, asked only when the row says writer: nil when it was not asked.
    private static func serverAbility(_ viewModel: EditorViewModel, asking: Bool) async -> ServerAbilityAnswer? {
        guard asking else { return nil }
        return await serverAbility(viewModel)
    }

    /// The server's `abilities.update` and `abilities.mention` for the document:
    /// nil when it did not answer (offline, a 5xx, a timeout, a missing route,
    /// an unreadable body, an expired session). A 403, an API 404, any other
    /// answer about the document and an answer naming another document are a
    /// reader answer (review Z2c, R1, as the headless gate reads them).
    private static func serverAbility(_ viewModel: EditorViewModel) async -> ServerAbilityAnswer {
        do {
            let document = try await viewModel.client.document(documentID: viewModel.documentID)
            let matchesDocument = document.id == viewModel.documentID
            let writer = DocumentAbilityAnswer.classify(document, asked: viewModel.documentID).writer == true
            return ServerAbilityAnswer(
                writer: writer,
                mention: writer ? document.abilities.mention : false,
                title: matchesDocument ? document.title : nil,
                updatedAt: matchesDocument ? document.updatedAt : nil,
                link: matchesDocument ? ServerLink(reach: document.linkReach, role: document.linkRole) : nil)
        } catch {
            let reader = DocumentAbilityAnswer.classify(error) == .reader
            return ServerAbilityAnswer(
                writer: reader ? false : nil,
                mention: reader ? false : nil,
                title: nil,
                updatedAt: nil)
        }
    }

    /// Joins the scope's live room when the native live gate holds, unless its
    /// socket is up already. Only a typing session goes live: a reader never
    /// opens a socket. A socket that ended is dialed again on the next
    /// reconnect refresh; backoff and background handling are PR09b.
    private func startLive(
        _ session: NativeEditorSession, scope: ReplicaScope, config: ServerConfig, viewModel: EditorViewModel,
        writer: Bool?
    ) {
        guard !viewModel.isLocalDocument, session.input != nil, !session.isClosed,
            nativeLiveCollaborationEligible(
                serverSupports: config.supportsNativeLiveCollaboration && config.collaborationOrg == scope.org,
                // Only a positive writer answer dials: an unanswered ability is not a licence to
                // write live (the row's `abilities.update` may be another account's).
                canUpdate: canUpdate && writer == true),
            // A denial a headless media commit learned (review Z2c) keeps a reader off the socket,
            // and a surface that is not writable (its journal removed by that denial, review Z2d)
            // never dials one, even after the denial is lifted: it recovers on reopen.
            !viewModel.saveCoordinator.isNativeReader(scope),
            registry.isWritable(scope),
            let binding = registry.liveBinding(for: scope), let collaboration
        else { return }
        let signedInUser = viewModel.signedInUser
        // A web re-login bumps the sign-in generation before the new cookies land.
        let signInIsCurrent = viewModel.saveCoordinator.signInIsCurrent?()
        // Background, foreground and the path's return reach the socket too.
        collaboration.addLifecycleObserver(binding)
        binding.connect(
            dial: { [weak collaboration] in collaboration?.nativeTransport(for: scope.documentID, config: config) },
            wireProtocol: CollaborationWireProtocol(config: config),
            documentName: scope.documentID.uuidString.lowercased(),
            // A cookie handover moves the sign-in generation before the cookies: nothing is dialed or sent then.
            isCurrent: { [weak session] in
                session.map { !$0.isClosed } == true && signedInUser.userID == scope.ownerUserID
                    && (signInIsCurrent?() ?? true)
            },
            // A 1000 close is the server's permission reset: ask again.
            isReader: { [weak viewModel] in
                guard let viewModel else { return false }
                return await Self.serverSaysReader(viewModel, asking: true)
            },
            becameReader: { [weak self, weak coordinator = viewModel.saveCoordinator] in
                guard let coordinator else { return }
                self?.becomeReader(scope, coordinator: coordinator)
            },
            localState: { [weak collaboration] in collaboration?.localAwarenessState })
        session.showAwareness(binding.awareness)
    }

    /// The server says this account may only read now: every surface of the
    /// scope stops writing (a key typed meanwhile becomes a recovery entry,
    /// what is journaled stays for HTTP) and no socket stays open.
    private func becomeReader(_ scope: ReplicaScope, coordinator: DocumentSaveCoordinator) {
        canUpdate = false
        canMention = false
        editUnavailableReason = .noEditAccess
        // No headless media commit trusts a cached `update: true` for this scope again (review Y1).
        coordinator.noteNativeReader(scope)
        registry.setWritable(nil, for: scope)
        registry.liveBinding(for: scope, create: false)?.disconnect()
    }

    /// Recomputes `editUnavailableReason` after a state/refresh change so transient
    /// reasons (`pendingSync`, `classicDraft`) do not remain stale.
    private func recomputeUnavailableReason(
        for session: NativeEditorSession, viewModel: EditorViewModel, hasEditAccess: Bool
    ) {
        guard session.input == nil else {
            editUnavailableReason = session.isWritable ? nil : .noEditAccess
            return
        }
        let next = unavailableReason(
            for: session, viewModel: viewModel, hasEditAccess: hasEditAccess,
            hasAccount: viewModel.signedInUser.userID != nil)
        // Typing is only installed on open, so a cleared hold still needs a reopen: keep the
        // transient note (it says "reopen it to edit") rather than leaving Edit disabled silently.
        switch editUnavailableReason {
        case .pendingSync?, .classicDraft?:
            editUnavailableReason = next ?? editUnavailableReason
        default:
            editUnavailableReason = next
        }
    }

    /// Computes why editing is unavailable when a `.native` session opens without typing.
    private func unavailableReason(
        for session: NativeEditorSession, viewModel: EditorViewModel, hasEditAccess: Bool, hasAccount: Bool
    ) -> NativeEditUnavailableReason? {
        let coordinator = viewModel.saveCoordinator
        let documentID = viewModel.documentID
        let hasClassicDraft = coordinator.storedDraft(documentID: documentID).map { $0.replica == nil } ?? false
        return Self.resolveUnavailableReason(
            hasEditAccess: hasEditAccess,
            hasAccount: hasAccount,
            isPendingDelete: viewModel.isDocumentPendingDelete,
            hasCheckpointedCreate: coordinator.hasCheckpointedCreate(forServerID: documentID),
            hasClassicDraft: hasClassicDraft,
            hasAnotherAccountsEdits: coordinator.hasClassicDraftOfAnotherAccount(documentID: documentID),
            session: session)
    }

    static func resolveUnavailableReason(
        hasEditAccess: Bool,
        hasAccount: Bool,
        isPendingDelete: Bool,
        hasCheckpointedCreate: Bool,
        hasClassicDraft: Bool,
        hasAnotherAccountsEdits: Bool = false,
        session: NativeEditorSession
    ) -> NativeEditUnavailableReason? {
        // First: until the account is confirmed nothing else about it is known, and editing
        // comes back by itself once it is.
        if !hasAccount { return .accountUnconfirmed }
        if !hasEditAccess { return .noEditAccess }
        if isPendingDelete { return .pendingDelete }
        if hasCheckpointedCreate { return .pendingSync }
        if hasClassicDraft { return .classicDraft }
        if hasAnotherAccountsEdits { return .anotherAccountsEdits }
        if !session.canType {
            if let unfamiliar = session.unfamiliarContent {
                return .unfamiliarContent(blockNode: unfamiliar.node, reason: unfamiliar.reason)
            }
            return .unfamiliarContent(
                blockNode: "",
                reason: session.hasUnsupportedRoot ? "unsupported root" : "unsupported markdown")
        }
        return nil
    }

    /// Typing also needs no pending create or delete and no classic draft — any account's: the
    /// seed's ownership marker would take the document from that account's classic writer.
    private func mayType(_ viewModel: EditorViewModel) -> Bool {
        let coordinator = viewModel.saveCoordinator
        let documentID = viewModel.documentID
        return !viewModel.isDocumentPendingDelete
            && !coordinator.hasCheckpointedCreate(forServerID: documentID)
            && !coordinator.hasClassicDraftOfAnyAccount(documentID: documentID)
    }

    /// The open that asked for an awaited result is still the one on screen.
    private func isCurrent(request: Int, viewModel: EditorViewModel, account: UUID?) -> Bool {
        generation == request && viewModel.signedInUser.userID == account
    }

    /// The fetch ended without an answer for a still-current open (connectivity or
    /// availability moved while it was in flight). There is no deadline to fall back
    /// on, so decide again from what is on the device rather than leave the spinner up:
    /// waiting classic edits → the waiting page; nothing cached → "Go online"; a cached
    /// copy or other pending work → its read-only page; otherwise the retryable error.
    private func settleWithoutAnswer(
        request: Int, viewModel: EditorViewModel, account: UUID?, isOffline: Bool,
        allowCachedClassicFallback: Bool = true
    ) {
        guard isCurrent(request: request, viewModel: viewModel, account: account), case .loading = route else {
            return
        }
        if hasWaitingClassicEdits(viewModel) {
            showWaitingClassicEdits(viewModel: viewModel, isOffline: isOffline, request: request)
        } else if offlineNeverOpened(
            viewModel, isOffline: isOffline, allowCachedClassicFallback: allowCachedClassicFallback)
        {
            showUnavailable(.offlineNeverOpened, viewModel: viewModel)
        } else if !canOpen(viewModel, isOffline: isOffline) {
            showPendingWork(viewModel: viewModel, isOffline: isOffline, request: request)
        } else {
            showUnavailable(.openFailed, viewModel: viewModel)
        }
    }

    /// The one route for a page the native editor cannot open: a tombstoned document or an
    /// offline cached body is shown read-only, waiting classic work (an unsent local page
    /// included) goes to its own page, and anything else is the retryable error.
    private func showPendingWork(viewModel: EditorViewModel, isOffline: Bool, request: Int) {
        if viewModel.isDocumentPendingDelete {
            showReadOnly(.pendingDelete, viewModel: viewModel)
        } else if hasWaitingClassicEdits(viewModel) {
            showWaitingClassicEdits(viewModel: viewModel, isOffline: isOffline, request: request)
        } else if isOffline || viewModel.availability.showsOfflineStatus,
            viewModel.contentCache.content(for: viewModel.documentID) != nil,
            // A cached config that says this server is not Docs 6 has no native state to show,
            // so the cached body is not a read-only page: it is the retryable error.
            viewModel.saveCoordinator.cachedServerConfig()?.usesCollaborationYDocServer != false
        {
            showReadOnly(.offlineCached, viewModel: viewModel)
        } else {
            showUnavailable(.openFailed, viewModel: viewModel)
        }
    }

    /// A page whose cached body is shown read-only: not writable, but native-active.
    private func showReadOnly(_ reason: NativeReadOnlyReason, viewModel: EditorViewModel) {
        let hadLocalCopy = viewModel.hasLocalCopy
        viewModel.seedNativeMetadataIfNeeded()
        if viewModel.contentCache.content(for: viewModel.documentID) == nil {
            viewModel.hasLocalCopy = hadLocalCopy
        }
        viewModel.setOpenEditorWritable(false)
        editUnavailableReason = nil
        route = .readOnly(reason)
    }

    /// Waiting classic work, including an unsent local page. A local page has no server config
    /// or ownership yet, so those two guards apply only to server documents.
    private func hasWaitingClassicEdits(_ viewModel: EditorViewModel) -> Bool {
        guard !viewModel.isDocumentPendingDelete else { return false }
        let coordinator = viewModel.saveCoordinator
        if !viewModel.isLocalDocument {
            guard coordinator.cachedServerConfig()?.usesCollaborationYDocServer != false else { return false }
            guard coordinator.nativeOwnership(documentID: viewModel.documentID) == .none else { return false }
        }
        return hasWaitingClassicOrCheckpointed(viewModel)
    }

    /// Fail-closed check for routing and waiting-route observation: matches owned waiting classic
    /// work as well as any checkpointed create for the current or still-unknown account so a launch
    /// open before `/users/me/` resolves never opens the empty server doc or holds a writable count
    /// that blocks migration.
    private func hasWaitingClassicOrCheckpointed(_ viewModel: EditorViewModel) -> Bool {
        viewModel.hasWaitingClassicWork
            || viewModel.saveCoordinator.hasCheckpointedCreate(forServerID: viewModel.documentID)
    }

    private func showWaitingClassicEdits(viewModel: EditorViewModel, isOffline: Bool, request: Int) {
        viewModel.seedWaitingClassicMetadataIfNeeded()
        viewModel.setOpenEditorWritable(false)
        editUnavailableReason = nil
        route = .waitingClassicEdits
        startObservingWaitingClassicWork(
            viewModel: viewModel, request: request, account: viewModel.signedInUser.userID)
        let offline = isOffline || viewModel.availability.showsOfflineStatus
        if !offline, viewModel.hasWaitingClassicWork,
            !viewModel.isWaitingClassicFailed, viewModel.visibleNativeSyncConflict == nil
        {
            startWaitingClassicDrain(viewModel: viewModel, request: request)
        }
    }

    /// Connectivity changed while on `.waitingClassicEdits`: coming online starts the serialized
    /// classic replay unless the draft is already `.failed`, unowned, or waiting on a conflict decision.
    func handleConnectivityChange(viewModel: EditorViewModel, isOffline: Bool) {
        lastIsOffline = isOffline
        guard isOpen, case .waitingClassicEdits = route else { return }
        let offline = isOffline || viewModel.availability.showsOfflineStatus
        guard !offline, viewModel.hasWaitingClassicWork,
            !viewModel.isWaitingClassicFailed, viewModel.visibleNativeSyncConflict == nil
        else { return }
        startWaitingClassicDrain(viewModel: viewModel, request: generation)
    }

    /// Manual Retry on `.waitingClassicEdits`: immediately switches the notice to "Syncing…",
    /// clears terminal `.failed` state, and runs the serialized sync pass.
    func retryWaitingClassicEdits(viewModel: EditorViewModel) async {
        guard isOpen, case .waitingClassicEdits = route else { return }
        guard viewModel.hasWaitingClassicWork else { return }
        let request = generation
        isWaitingClassicSyncing = true
        defer {
            if generation == request {
                isWaitingClassicSyncing = false
            }
        }
        await viewModel.saveCoordinator.retryClassicDraft(documentID: viewModel.documentID)
    }

    /// Confirmed Discard on `.waitingClassicEdits`: removes the local classic draft, queued save,
    /// pending attachments, failure state and checkpoint without deleting the server document,
    /// then reopens natively (or shows `.unavailable` when offline or unreachable).
    func discardWaitingClassicEdits(
        viewModel: EditorViewModel, isOffline: Bool, canUpdate: Bool, canMention: Bool = false
    ) async {
        // An unsent page is never discarded here: it stays on the device until it uploads.
        guard isOpen, case .waitingClassicEdits = route, !viewModel.isLocalDocument else { return }
        let coordinator = viewModel.saveCoordinator
        waitingWorkTask?.cancel()
        waitingWorkTask = nil
        waitingDrainTask?.cancel()
        waitingDrainTask = nil
        isWaitingClassicSyncing = false
        guard coordinator.discardClassicDraft(documentID: viewModel.documentID) else {
            startObservingWaitingClassicWork(
                viewModel: viewModel, request: generation, account: viewModel.signedInUser.userID)
            return
        }
        if isOffline || viewModel.availability.showsOfflineStatus {
            lastIsOffline = isOffline
            self.rowCanUpdate = canUpdate
            self.rowCanMention = canMention
            showUnavailable(.offlineNeverOpened, viewModel: viewModel)
            return
        }
        close()
        await open(
            viewModel: viewModel, isOffline: isOffline, canUpdate: canUpdate, canMention: canMention,
            allowCachedClassicFallback: false)
    }

    private func startWaitingClassicDrain(viewModel: EditorViewModel, request: Int) {
        guard waitingDrainTask == nil else { return }
        isWaitingClassicSyncing = true
        waitingDrainTask = Task { @MainActor [weak self, weak viewModel] in
            defer {
                if let self, self.generation == request {
                    self.waitingDrainTask = nil
                    self.isWaitingClassicSyncing = false
                }
            }
            guard let viewModel else { return }
            await viewModel.saveCoordinator.syncPendingDraftsAndAwaitCompletion()
        }
    }

    private func startObservingWaitingClassicWork(viewModel: EditorViewModel, request: Int, account: UUID?) {
        waitingWorkTask?.cancel()
        waitingWorkTask = Task { @MainActor [weak self, weak viewModel] in
            while let self, let viewModel, !Task.isCancelled, self.isOpen, self.generation == request {
                guard case .waitingClassicEdits = self.route else { return }
                let accountChanged = viewModel.signedInUserID != account
                if accountChanged || !self.hasWaitingClassicOrCheckpointed(viewModel) {
                    if !viewModel.isDocumentPendingDelete {
                        self.reopen(
                            viewModel: viewModel,
                            isOffline: self.lastIsOffline || viewModel.availability.isOffline,
                            canUpdate: self.rowCanUpdate,
                            canMention: self.rowCanMention)
                    }
                    return
                }
                await self.waitForWaitingClassicWorkChange(viewModel: viewModel, account: account)
            }
        }
    }

    private func waitForWaitingClassicWorkChange(viewModel: EditorViewModel, account: UUID?) async {
        let stream = AsyncStream<Void> { continuation in
            var shouldReopen = false
            withObservationTracking {
                shouldReopen =
                    viewModel.signedInUserID != account || !self.hasWaitingClassicOrCheckpointed(viewModel)
                _ = viewModel.isDocumentPendingDelete
            } onChange: {
                continuation.yield()
                continuation.finish()
            }
            if shouldReopen {
                continuation.yield()
                continuation.finish()
            }
        }
        for await _ in stream { break }
    }

    /// Availability moved under an awaited fetch: the fetch yields nothing and the
    /// opener settles the route from what is on the device (`settleWithoutAnswer`).
    private func availabilityMoved(_ viewModel: EditorViewModel, isOffline: Bool) -> Bool {
        isOffline || viewModel.availability.showsOfflineStatus
    }

    private func canOpen(_ viewModel: EditorViewModel, isOffline: Bool) -> Bool {
        // Transport evidence only skips this optional prefetch; the pending-work
        // routes keep their own cache/retry controls so they can recover.
        canOpenIgnoringConnectivity(viewModel)
            && !isOffline && !viewModel.availability.showsOfflineStatus
    }

    /// The pending-work gates, without the connectivity ones.
    private func canOpenIgnoringConnectivity(_ viewModel: EditorViewModel) -> Bool {
        !viewModel.isLocalDocument
            && !viewModel.isDocumentPendingDelete
            && !viewModel.saveCoordinator.hasCheckpointedCreate(forServerID: viewModel.documentID)
            && viewModel.saveCoordinator.storedDraft(documentID: viewModel.documentID) == nil
            && viewModel.saveCoordinator.pendingSave(documentID: viewModel.documentID) == nil
    }

    /// Offline or unreachable, with no replica and no cached copy (or post-Discard, where a
    /// cached copy must not reopen the page the user just discarded).
    private func offlineNeverOpened(
        _ viewModel: EditorViewModel, isOffline: Bool, allowCachedClassicFallback: Bool = true
    ) -> Bool {
        canOpenIgnoringConnectivity(viewModel)
            && (isOffline || viewModel.availability.showsOfflineStatus)
            && (!allowCachedClassicFallback || viewModel.contentCache.content(for: viewModel.documentID) == nil)
    }

    /// The native surface owns the route with no document to show.
    private func showUnavailable(_ reason: NativeOpenUnavailable, viewModel: EditorViewModel) {
        // Cached subpages still show; a local copy is claimed only when one is on the
        // device (an open that failed online may have nothing cached).
        let hadLocalCopy = viewModel.hasLocalCopy
        viewModel.seedNativeMetadataIfNeeded()
        if viewModel.contentCache.content(for: viewModel.documentID) == nil {
            viewModel.hasLocalCopy = hadLocalCopy
        }
        viewModel.setOpenEditorWritable(true)
        editUnavailableReason = nil
        route = .unavailable(reason)
    }

    /// The classic editor's terminal 404/403 state: its banner over an empty page, subpage rows cleared.
    private func showNoLongerAvailable(viewModel: EditorViewModel, diagnosticsMarker: Int?) {
        showUnavailable(.noLongerAvailable, viewModel: viewModel)
        viewModel.recordNativeUnavailableError(after: diagnosticsMarker)
        showsRefusalBanner = true
    }

    /// The native error state's Retry: close, then run the open again.
    /// A no-op once the page was closed (navigating away cancels the retry, so a
    /// late tap never installs a session for a screen that is gone).
    func retry(viewModel: EditorViewModel, isOffline: Bool, canUpdate: Bool = false, canMention: Bool = false) async {
        guard isOpen else { return }
        close()
        await open(viewModel: viewModel, isOffline: isOffline, canUpdate: canUpdate, canMention: canMention)
    }

    /// Closing flushes a debounced save before the replica goes away.
    func close() {
        activeViewModel = nil
        isOpen = false
        serverLink = nil
        canUpdate = false
        rowCanUpdate = false
        canMention = false
        rowCanMention = false
        isWaitingClassicSyncing = false
        generation += 1
        reopenTask?.cancel()
        reopenTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        offlineCacheRefreshTask?.cancel()
        offlineCacheRefreshTask = nil
        waitingDrainTask?.cancel()
        waitingDrainTask = nil
        waitingWorkTask?.cancel()
        waitingWorkTask = nil
        pendingOpen?.finish()
        pendingOpen = nil
        editUnavailableReason = nil
        switch route {
        case .native(let session):
            closing = session.close()
            route = .loading
        case .waitingClassicEdits, .preservedUnavailable, .unavailable, .readOnly:
            route = .loading
        case .loading:
            break
        }
    }
}
