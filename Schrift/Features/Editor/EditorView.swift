import SwiftUI

/// Either a fixed localized string, or the "Synced %@" template with the
/// relative-time portion already resolved by `RelativeDateTimeFormatter` —
/// which is itself locale-aware (like `documentRowDate`), so it needs no
/// lookup in `Strings_en`. The view resolves either case to display text via
/// `LocalizationStore`.
enum SyncCaptionText: Equatable {
    case key(L10nKey)
    case syncedAgo(String)
}

/// "Synced X ago" caption for the editor header. Pure — `now` is a parameter
/// (note `documentRowDate` reads `Date()` internally and is untestable; this
/// one is driven by a `TimelineView` tick so it must not) — and `locale`
/// mirrors `documentRowDate`'s so the relative-time wording follows the app's
/// chosen language, not the system's.
func syncStatusCaption(lastSyncedAt: Date, now: Date, locale: Locale) -> SyncCaptionText {
    if now.timeIntervalSince(lastSyncedAt) < 60 {
        return .key(.editor_sync_just_now)
    }
    return .syncedAgo(RelativeDateFormatterCache.shared.string(for: lastSyncedAt, relativeTo: now, locale: locale))
}

/// The editor header's sync caption, and whether it doubles as a retry button.
struct SyncCaption: Equatable {
    let text: SyncCaptionText
    let offersRetry: Bool
}

/// Caption precedence: (0) a **recorded sync conflict** outranks everything, because it
/// *holds* the push — no retry here can run and no sync is coming until the user answers
/// the pill, so the caption states only the true part ("Saved on this device") and offers
/// no affordance. (1) a **failed save** wins over the rest, including the offline wording —
/// it is the only affordance that retries the save, and the reading surface has no other
/// retry. (1b) a **queued offline save** (`.pendingSync`) is its own tier just below: its
/// "syncs when online" caption beats the generic offline wording, and it doubles as a
/// manual retry when the device is online (where the auto-sync triggers can't fire).
/// (1c) **dirty** content sits above the generic offline wording, because dirty means "not
/// on disk yet" while that wording asserts durability; `saveStatusDisplay` keeps the same
/// truth on the editing surface, where `.dirty` holds its Save funnel even under a
/// conflict. The native save state never reports `.dirty` today, so this tier is defensive
/// rather than reachable in normal operation.
/// (2) other unsaved local content → save wording (a previously-synced doc with a stranded
/// draft must not read "Not synced yet"); (3) synced → "Synced X ago"; (4) neither.
/// `isOffline` is the display signal (path, Work Offline or transport evidence); `controlsOffline` is
/// the controls signal (path down or Work Offline), which alone decides whether the retry is offered.
func syncCaption(
    hasUnsavedLocalContent: Bool,
    hasConflict: Bool,
    isOffline: Bool,
    controlsOffline: Bool,
    saveState: EditorViewModel.SaveState,
    lastSyncedAt: Date?,
    now: Date,
    locale: Locale
) -> SyncCaption {
    // A standing conflict outranks *everything*, including "Synced X ago". It was nested inside
    // `hasUnsavedLocalContent`, so a conflict that is still recorded and still holding every push
    // could render as "Synced 5 min ago" — telling the user they are in sync while their next
    // save is parked behind a question they have not answered.
    if hasConflict {
        return SyncCaption(text: .key(.editor_sync_saved_on_device), offersRetry: false)
    }
    if hasUnsavedLocalContent {
        if case .failed = saveState {
            return SyncCaption(text: .key(.editor_sync_save_failed), offersRetry: true)
        }
        // A queued offline save gets its own caption, above the generic offline one:
        // it promises the edit will sync, not merely that it's on the device. When
        // the device is actually online (a 5xx / rate limit / HTTP-3 stall parked the
        // save), the reconnect/foreground auto-sync triggers can't fire, so the
        // caption doubles as a manual retry; offline it stays passive (reconnect
        // handles it). "Offline" for the retry is the path/Work Offline signal
        // (`controlsOffline`), not the display one: transport evidence alone must not hide a
        // control, because tapping it is the only request that can observe the server
        // coming back.
        if case .pendingSync = saveState {
            return SyncCaption(text: .key(.editor_sync_pending_sync), offersRetry: !controlsOffline)
        }
        // Above the offline wording: content is not on disk until the flush writes
        // the draft, so "Saved on this device" would be a lie here.
        if case .dirty = saveState {
            return SyncCaption(text: .key(.editor_sync_edited_just_now), offersRetry: false)
        }
        if isOffline { return SyncCaption(text: .key(.editor_sync_saved_on_device), offersRetry: false) }
        switch saveState {
        case .saving: return SyncCaption(text: .key(.editor_saving), offersRetry: false)
        case .saved: return SyncCaption(text: .key(.editor_saved), offersRetry: false)
        case .failed: return SyncCaption(text: .key(.editor_sync_save_failed), offersRetry: true)
        case .pendingSync: return SyncCaption(text: .key(.editor_sync_pending_sync), offersRetry: false)
        case .dirty, .idle: return SyncCaption(text: .key(.editor_sync_edited_just_now), offersRetry: false)
        }
    }
    if let lastSyncedAt {
        return SyncCaption(
            text: syncStatusCaption(lastSyncedAt: lastSyncedAt, now: now, locale: locale), offersRetry: false)
    }
    return SyncCaption(text: .key(.editor_sync_not_synced_yet), offersRetry: false)
}

/// The sync caption, and the retry affordance it becomes when the save can be
/// retried. Both editor surfaces draw it — the reading one always, the editing
/// one whenever `saveStatusDisplay` has nothing of its own to add.
///
/// Its own view rather than a helper on `EditorView` so the tap target can be
/// *measured* (`EditorViewTests`) instead of asserted. It takes resolved strings
/// rather than `L10nKey`s, which keeps it free of `LocalizationStore` and makes
/// it hostable with nothing injected.
struct SyncCaptionLabel: View {
    @Environment(\.docsTheme) private var theme
    let offersRetry: Bool
    let text: String
    let retryAccessibilityLabel: String
    /// The passive caption's colour; nil keeps `textTertiary`. The Mac header's
    /// quiet line passes `textSecondary`.
    var passiveColor: Color? = nil
    var onRetry: () -> Void

    var body: some View {
        if offersRetry {
            Button(action: onRetry) {
                Text(text)
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.textBrand)
                    // The floor and the shape go on the **label**, exactly as
                    // `SaveStatusIndicator` puts them on its own. A plain
                    // `Button` hit-tests the shape its label draws, and a `Text`
                    // draws one line — so a row floored around this leaves the
                    // target the ~16pt strip it always was. This is the only
                    // affordance that unpins a document whose save failed, so it
                    // is the last one that should be hard to hit.
                    .frame(minHeight: DocsSpacing.controlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(retryAccessibilityLabel)
        } else {
            // No floor: nothing here is tappable, and the row it sits in carries
            // its own so the slot's height does not move when the state changes.
            Text(text)
                .font(DocsFont.footnote)
                .foregroundStyle(passiveColor ?? theme.colors.textTertiary)
        }
    }
}

/// The editor toolbar's trailing actions, as an ordered list of intents. Pure so
/// the edit/done swap is unit-testable without SwiftUI — the view maps each case
/// to a `ToolbarItem`.
///
/// Reading mode exposes **Edit unconditionally**, offline included: editing
/// offline queues through the write-ahead draft pipeline (the draft is on disk
/// before the PATCH is attempted, a transport failure parks the save at
/// `.pendingSync`, and the reconnect/foreground/launch triggers replay it).
/// `isOffline` only hides Share. What keeps Edit safe on a document whose
/// content never loaded is the native open route: it only mounts a typeable
/// session once the document's replica is seeded, and shows a read-only or
/// unavailable route otherwise.
///
/// Editing mode swaps Edit for **Done** in the same slot and keeps the rest.
enum EditorToolbarAction: Equatable {
    case edit
    case done
    case share
    case options
}

/// Share addresses the server's copy, so it is hidden for local documents and while
/// offline. Edit/Done and Options remain reachable for durable local work.
func editorToolbarActions(isEditing: Bool, isLocal: Bool = false, isOffline: Bool = false) -> [EditorToolbarAction] {
    var actions: [EditorToolbarAction] = [isEditing ? .done : .edit]
    if !isLocal && !isOffline { actions.append(.share) }
    actions.append(.options)
    return actions
}

/// Holds the editor's other presentations back while the outline sheet is on screen.
///
/// The outline keeps the canvas, the toolbar and the formatting bar interactive behind it, so
/// anything can ask to present meanwhile: Share and Options, the Pages drawer, the formatting bar's
/// link and attach buttons, the slash menu's Photo and File, a link's Edit, a sub-page row's Move
/// and Delete, a sync conflict, an attachment card's QuickLook preview (handed up through
/// `AttachmentPreviewAction`). Navigation away from the document is held the same way, by
/// `OutlineHeldNavigation`. SwiftUI shows one presentation at a time, so any of them presented
/// over the outline would silently fail (leaving its flag set, so the next attempt does nothing) or
/// pop up later. Instead every request stays set but is *held*: the outline is asked to close, and
/// once its sheet has finished dismissing the request is released and presents. Nothing is reset,
/// so no request is dropped, and a slash command's consumed "/photo" still opens its picker.
struct OutlinePresentationGate: Equatable {
    /// From the moment the outline sheet appears until it has finished dismissing. Set on
    /// appearance rather than on request, so an outline that never managed to present cannot
    /// hold everything else back for good.
    private(set) var isOutlineOnScreen = false

    mutating func outlineAppeared() { isOutlineOnScreen = true }
    mutating func outlineDismissed() { isOutlineOnScreen = false }

    /// Whether a requested presentation may come up now.
    func releases(_ isRequested: Bool) -> Bool {
        isRequested && !isOutlineOnScreen
    }

    /// The item an item-driven presentation may show now: `nil` while it is held.
    func release<Item>(_ item: Item?) -> Item? {
        isOutlineOnScreen ? nil : item
    }

    /// Whether the outline should close because something else asked to present.
    func closesOutline(hasPendingRequest: Bool) -> Bool {
        hasPendingRequest && isOutlineOnScreen
    }
}

/// A navigation away from this document, held until the outline sheet has gone.
///
/// The outline is a sheet on this screen, and this screen stays alive underneath a pushed
/// document, so a push made while the outline is up (a page chip or a Subpages row tapped on the
/// canvas behind it) would leave the outline over the new document, listing the old one's
/// headings. Instead the destination is held, the outline closes, and the destination is handed
/// back from the outline's `onDismiss`. With the outline not on screen it goes straight through.
struct OutlineHeldNavigation<Destination> {
    private(set) var pending: Destination?

    var isHolding: Bool { pending != nil }

    /// The destination to navigate to now, or `nil` when it is held until the outline has dismissed.
    /// A newer request replaces a held one: only the last tap is followed.
    mutating func request(_ destination: Destination, isOutlineOnScreen: Bool) -> Destination? {
        guard isOutlineOnScreen else {
            pending = nil
            return destination
        }
        pending = destination
        return nil
    }

    /// The held destination, now that the outline has finished dismissing. Handed out once.
    mutating func takeAfterOutlineDismissed() -> Destination? {
        defer { pending = nil }
        return pending
    }
}

/// Where the editor sends the user when they leave this document for another one.
enum EditorNavigation {
    /// An existing document: a page chip, a Subpages row or a drawer row.
    case open(Document)
    /// A page just created here: "Add a subpage" or the drawer's footer of the same name.
    case created(Document)
}

/// How many peers to present, or `nil` when presence should not be shown at all.
///
/// Offline suppresses it: peer state is whatever the socket last said, and
/// presenting a stale count as live would be a small lie.
///
/// Availability follows the current network path and Work Offline preference.
func presentedPeerCount(peerCount: Int, isOffline: Bool) -> Int? {
    guard !isOffline, peerCount > 0 else { return nil }
    return peerCount
}

/// Whether a sign-in change reopens the native editor. A waiting-classic drain must re-ask under
/// the account now known, and a native session with no input row was opened while the account was
/// unconfirmed (read-only), so it re-asks too, as does a preserved-unavailable page (its local copy
/// may be the account now named). A mounted native editor keeps its session.
@MainActor
func nativeEditorReopensOnSignInChange(route: NativeEditorOpen.Route) -> Bool {
    switch route {
    case .waitingClassicEdits: return true
    case .native(let session): return session.input == nil
    case .preservedUnavailable: return true
    case .loading, .unavailable, .readOnly: return false
    }
}

/// Whether an open that settled on `route` lists the page's subpages. A tombstoned page shows its
/// cached body and the undo banner, and one the server no longer serves had its rows cleared: there
/// is nothing to list.
func nativeOpenListsChildren(route: NativeEditorOpen.Route) -> Bool {
    switch route {
    case .readOnly(.pendingDelete), .unavailable(.noLongerAvailable): return false
    case .loading, .native, .waitingClassicEdits, .preservedUnavailable, .unavailable, .readOnly: return true
    }
}

/// Whether the screen offers to file a new child under the open page — the Subpages section's
/// "Add a subpage" and the Pages drawer's footer of the same name. A page the server says is gone has no
/// parent to file under, and a conflict 404 or a landed deletion keeps the `.native` route
/// while `isUnavailable` is set, so the route alone is not enough.
///
/// `canCreateChild` is the server's `childrenCreate` for the open page, so someone who can only
/// read it is not offered a page they cannot create. It reads **false** where there is no server
/// answer (the editor was opened without a row) — the same fail-closed rule Move and Delete
/// follow — and **true** for a locally-created page, whose record claims nothing the server would
/// allow for an id it has never seen while minting a local sub-page works perfectly well.
func nativeOffersAddChild(route: NativeEditorOpen.Route, isUnavailable: Bool, canCreateChild: Bool) -> Bool {
    nativeOpenListsChildren(route: route) && !isUnavailable && canCreateChild
}

/// Presents the route NativeEditorOpen selects at each open or reopen.
struct EditorView: View {
    let viewModel: EditorViewModel
    let reach: LinkReach
    let serverOrigin: String
    /// The Pages drawer's store; nil reads the view model's, which is bound to its server.
    var childrenCache: DocumentChildrenCacheStore? = nil
    var linkRole: LinkRole? = nil
    var initialIsFavorite: Bool = false
    var pinRow: Document? = nil
    var isOffline: Bool = false
    var onDeleted: (() -> Void)? = nil
    var onOpenDocument: ((Document) -> Void)? = nil
    var onCreatedDocument: ((Document) -> Void)? = nil
    /// The document was refused (404/403) and the screen went terminal.
    var onUnavailable: (() -> Void)? = nil
    /// Whether the Mac sidebar is open; the pages-tree toolbar button is hidden while it is.
    var sidebarVisible: Bool = true
    /// `SessionStore.signInGeneration`: a change means the session under this
    /// screen may be another account's, so the native route is closed and
    /// reopened rather than left typing into the previous account's replica.
    var signInGeneration: Int = 0
    @State private var nativeOpen = NativeEditorOpen()
    @State private var mentionLoader: NativeMentionAccessLoader?
    @State private var childrenLoadTask: Task<Void, Never>?
    /// The app's replica registry (PR08c); hosts without one keep the open's own.
    @Environment(NativeSessionRegistry.self) private var nativeSessions: NativeSessionRegistry?
    /// Dials the native live socket (PR09a); hosts without one stay HTTP-only.
    @Environment(DocumentCollaborationManager.self) private var collaboration: DocumentCollaborationManager?
    @Environment(LocalizationStore.self) private var loc
    @Environment(\.scenePhase) private var scenePhase

    private var showsOffline: Bool { isOffline || viewModel.availability.isOffline }

    var body: some View {
        Group {
            switch nativeOpen.route {
            case .loading, .native, .waitingClassicEdits, .preservedUnavailable, .unavailable, .readOnly:
                NativeDocumentShellView(
                    route: nativeOpen.route,
                    nativeOpen: nativeOpen,
                    viewModel: viewModel,
                    reach: reach,
                    serverOrigin: serverOrigin,
                    childrenCache: childrenCache ?? viewModel.childrenCache,
                    linkRole: linkRole,
                    initialIsFavorite: initialIsFavorite,
                    pinRow: pinRow,
                    isOffline: isOffline,
                    onDeleted: onDeleted,
                    onOpenDocument: onOpenDocument,
                    onCreatedDocument: onCreatedDocument,
                    sidebarVisible: sidebarVisible,
                    makeInlinePickerSource: makeInlinePickerSource,
                    onReopenAfterUndo: {
                        nativeOpen.close()
                        await openNative()
                    })
            }
        }
        .task { await openNative() }
        .onDisappear {
            childrenLoadTask?.cancel()
            childrenLoadTask = nil
            nativeOpen.flushPendingSave()
            nativeOpen.close()
            mentionLoader?.reset()
        }
        // The journal is already durable; this hands the debounced save to the
        // coordinator, whose background task carries it.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || phase == .inactive { nativeOpen.flushPendingSave() }
        }
        .onChange(of: showsOffline) { _, offline in
            syncMentionLoader()
            if case .native(let session) = nativeOpen.route {
                session.input?.refreshInlinePicker()
            }
            switch nativeOpen.route {
            case .loading, .waitingClassicEdits:
                nativeOpen.handleConnectivityChange(viewModel: viewModel, isOffline: offline)
            case .native, .preservedUnavailable, .unavailable, .readOnly:
                break
            }
            guard !offline else { return }
            nativeOpen.refreshInBackground(viewModel: viewModel, isOffline: showsOffline)
            switch nativeOpen.route {
            case .readOnly(.offlineCached), .unavailable:
                // Back online: the cached read-only page or the error state reopens natively.
                nativeOpen.reopenWhenOnline(viewModel: viewModel, isOffline: showsOffline)
            case .loading, .native, .waitingClassicEdits, .preservedUnavailable, .readOnly:
                childrenLoadTask?.cancel()
                childrenLoadTask = Task { await viewModel.loadChildren() }
            }
        }
        // Reachability can recover without the path changing (Wi-Fi without internet), which
        // `showsOffline` does not see: the cached read-only page reopens on that edge too.
        .onChange(of: viewModel.availability.showsOfflineStatus) { _, offline in
            guard !offline else { return }
            nativeOpen.reopenWhenOnline(viewModel: viewModel, isOffline: showsOffline)
        }
        // An undo from elsewhere (the sidebar row) clears the tombstone while this page still
        // shows `.readOnly(.pendingDelete)`: reopen it rather than leave it stuck read-only.
        .onChange(of: viewModel.isDocumentPendingDelete) { wasPending, isPending in
            guard wasPending, !isPending, case .readOnly(.pendingDelete) = nativeOpen.route else { return }
            nativeOpen.reopen(
                viewModel: viewModel, isOffline: showsOffline,
                canUpdate: pinRow?.abilities.update == true,
                canMention: pinRow?.abilities.mention == true)
        }
        .onChange(of: nativeOpen.isNativeSessionRoute) { wasNative, isNative in
            guard !wasNative && isNative else { return }
            syncMentionLoader()
            childrenLoadTask?.cancel()
            childrenLoadTask = Task { await viewModel.loadChildren() }
        }
        .onChange(of: signInGeneration) { _, _ in
            syncMentionLoader()
            nativeOpen.reopen(
                viewModel: viewModel, isOffline: showsOffline,
                canUpdate: pinRow?.abilities.update == true,
                canMention: pinRow?.abilities.mention == true)
        }
        .onChange(of: nativeOpen.canMention) { _, _ in
            syncMentionLoader()
            if case .native(let session) = nativeOpen.route {
                session.input?.refreshInlinePicker()
            }
        }
        .onChange(of: viewModel.signedInUserID) { _, _ in
            syncMentionLoader()
            if case .native(let session) = nativeOpen.route {
                session.input?.refreshInlinePicker()
            }
            guard nativeEditorReopensOnSignInChange(route: nativeOpen.route) else { return }
            nativeOpen.reopen(
                viewModel: viewModel, isOffline: showsOffline,
                canUpdate: pinRow?.abilities.update == true,
                canMention: pinRow?.abilities.mention == true)
        }
        .onChange(of: viewModel.isLocalDocument) { _, _ in
            syncMentionLoader()
            if case .native(let session) = nativeOpen.route {
                session.input?.refreshInlinePicker()
            }
        }
        // A 404/403 made the screen terminal. The split view falls back to its blank page when
        // the document it restored at launch is the one refused.
        .onChange(of: viewModel.isUnavailable) { _, unavailable in
            if unavailable { onUnavailable?() }
        }
    }

    private func openNative() async {
        syncMentionLoader()
        if let nativeSessions { nativeOpen.registry = nativeSessions }
        nativeOpen.collaboration = collaboration
        // Both navigation surfaces pass the server Document as pinRow. Missing
        // metadata fails closed to the read-only view.
        await nativeOpen.open(
            viewModel: viewModel, isOffline: showsOffline,
            canUpdate: pinRow?.abilities.update == true,
            canMention: pinRow?.abilities.mention == true)
        guard !Task.isCancelled else { return }
        syncMentionLoader()
        guard nativeOpenListsChildren(route: nativeOpen.route) else { return }
        await viewModel.loadChildren()
    }

    private var currentMentionScope: NativeMentionAccessLoader.Scope {
        NativeMentionAccessLoader.Scope(
            serverOrigin: serverOrigin,
            ownerUserID: viewModel.signedInUser.userID,
            documentID: viewModel.documentID,
            signInGeneration: signInGeneration)
    }

    private func syncMentionLoader() {
        let scope = currentMentionScope
        let canMention = nativeOpen.canMention
        let isLocal = viewModel.isLocalDocument
        let offline = showsOffline
        if let mentionLoader {
            mentionLoader.update(
                scope: scope, canMention: canMention, isLocalDocument: isLocal, isOffline: offline)
        } else {
            mentionLoader = NativeMentionAccessLoader(
                client: viewModel.client, scope: scope, canMention: canMention,
                isLocalDocument: isLocal, isOffline: offline)
        }
    }

    private func makeInlinePickerSource() -> NativeInlinePickerSource {
        let loader = mentionLoader
        let serverOrigin = self.serverOrigin
        return NativeInlinePickerSource(
            canInsertPageLink: { !documentLinkHost(forOrigin: serverOrigin).isEmpty },
            pageLinkCandidates: { [viewModel] in viewModel.nativePageLinkCandidates() },
            excludedDocumentID: viewModel.documentID,
            onRecordDocumentTitle: { [viewModel] id, title in
                viewModel.recordNativeDocumentTitle(title, for: id)
            },
            canMention: { [nativeOpen, viewModel] in
                nativeOpen.canMention && !viewModel.isLocalDocument && viewModel.signedInUser.userID != nil
            },
            mentionState: { loader?.state ?? .idle },
            requestMentions: { key in
                loader?.requestMentions(for: key)
            },
            clearMentionFailure: {
                loader?.clearFailure()
            })
    }
}

#Preview {
    let client = DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)
    EditorView(
        viewModel: EditorViewModel(
            client: client,
            documentID: UUID(),
            title: "Q3 Planning",
            saveCoordinator: DocumentSaveCoordinator(client: client, backgroundTasks: .noop),
            serverOrigin: "https://docs.llun.dev"
        ),
        reach: .restricted,
        serverOrigin: "https://docs.llun.dev"
    )
    .environment(LocalizationStore())
    .environment(DocumentCollaborationManager.inert())
    .environment(AttachmentLoader.inert())
    .environment(ImageLoader.inert())
}

/// Shared label geometry for the editor's actionable conflict and update notices.
struct EditorNoticeLabel: View {
    @Environment(\.docsTheme) private var theme
    let icon: MaterialIcon
    let title: String
    let foreground: Color

    var body: some View {
        HStack(spacing: DocsSpacing.space2xs) {
            MaterialSymbol(icon, size: 13)
            Text(title).font(DocsFont.footnote)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, DocsSpacing.spaceSM)
        .padding(.vertical, DocsSpacing.space2xs)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .background(Capsule().fill(theme.colors.gray050))
        .contentShape(Capsule())
    }
}

// MARK: - Loading

/// The editor's first-load state: placeholder bars where the document header and its first
/// lines will appear, on an otherwise empty page.
///
/// A skeleton rather than a spinner, per the handoff's loading rule, laid out on the reading
/// surface's own gutter and header spacing so the title lands where its bar was. A document
/// opened with an unconsumed creation intent never shows it: it opens straight into editing
/// (`EditorViewModel.seedNewlyCreatedDocument`), since its body is empty by construction.
///
/// It **fills what it is offered** rather than sizing to its content, because the page
/// background is painted behind the column it sits in: sized to a spinner, that column was
/// a spinner wide, and a Paper (or any non-white) theme showed its colour only as a strip
/// down the middle of the screen. `EditorLoadingPlaceholderTests` measures it against a
/// full-screen proposal.
struct EditorLoadingPlaceholder: View {
    @Environment(LocalizationStore.self) private var loc

    /// Fixed rhythm, like `SkeletonList`'s, so the placeholder doesn't reshuffle on redraw.
    static let bodyLineFractions: [CGFloat] = [1, 0.92, 0.97, 0.6]

    /// Known document title when opened from a list. Non-empty titles render the real
    /// `EditorDocumentHeader` so the title does not flash to a skeleton bar and back.
    var title: String? = nil
    var reach: LinkReach = .restricted

    var resolvedKnownTitle: String? {
        guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return title
    }

    var body: some View {
        let knownTitle = resolvedKnownTitle
        let content = VStack(alignment: .leading, spacing: EditorBlockMetrics.blockSpacing) {
            if let knownTitle {
                EditorDocumentHeader(
                    title: knownTitle, onEditTitle: nil, reach: reach, peers: []
                ) {
                    Skeleton(width: 92, height: 11)
                        .accessibilityHidden(true)
                }
                .padding(
                    .bottom,
                    EditorDocumentHeaderMetrics.headerToBodySpacing(mac: DocsPlatform.isMac)
                        - EditorBlockMetrics.blockSpacing)

                VStack(alignment: .leading, spacing: EditorBlockMetrics.blockSpacing) {
                    ForEach(Array(Self.bodyLineFractions.enumerated()), id: \.offset) { _, fraction in
                        SkeletonLine(fraction: fraction, height: 13)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(loc[.common_loading])
            } else {
                VStack(alignment: .leading, spacing: EditorDocumentHeaderMetrics.titleToMetadataSpacing) {
                    SkeletonLine(fraction: 0.62, height: 28)
                    HStack(spacing: DocsSpacing.spaceXS) {
                        Skeleton(width: 76, height: 20, cornerRadius: DocsRadius.pill)
                        Skeleton(width: 92, height: 11)
                    }
                    .frame(
                        minHeight: EditorDocumentHeaderMetrics.metadataRowMinHeight(mac: DocsPlatform.isMac),
                        alignment: .leading)
                }
                .padding(
                    .bottom,
                    EditorDocumentHeaderMetrics.headerToBodySpacing(mac: DocsPlatform.isMac)
                        - EditorBlockMetrics.blockSpacing)

                ForEach(Array(Self.bodyLineFractions.enumerated()), id: \.offset) { _, fraction in
                    SkeletonLine(fraction: fraction, height: 13)
                }
            }
        }
        .padding(.horizontal, EditorBlockMetrics.gutter)
        .padding(.top, EditorDocumentHeaderMetrics.topPadding(mac: DocsPlatform.isMac))
        .frame(maxWidth: .infinity, alignment: .leading)
        .readingColumn()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        if knownTitle != nil {
            content
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(loc[.common_loading])
        }
    }
}

/// One placeholder text line, a fraction of the column wide.
private struct SkeletonLine: View {
    let fraction: CGFloat
    let height: CGFloat

    var body: some View {
        GeometryReader { proxy in
            Skeleton(width: proxy.size.width * fraction, height: height)
        }
        .frame(height: height)
    }
}

#Preview("Loading placeholder") {
    EditorLoadingPlaceholder()
        .environment(LocalizationStore())
}

#Preview("Loading placeholder, known title") {
    EditorLoadingPlaceholder(title: "Q3 Planning", reach: .restricted)
        .environment(LocalizationStore())
}

#Preview("Loading placeholder, dark") {
    EditorLoadingPlaceholder()
        .environment(LocalizationStore())
        .preferredColorScheme(.dark)
}
