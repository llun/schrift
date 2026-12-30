import Foundation
import Observation
import UIKit

/// Explains why native editing is unavailable when a document opens in read-only
/// mode (because `session.input` is `nil`, the route is preserved-unavailable,
/// or `session.isWritable` is `false`).
enum NativeEditUnavailableReason: Equatable, Sendable {
    /// A block, prop, or root cannot be authored or shadow-exported losslessly yet.
    /// `blockNode` names the offending block type (never document text), and
    /// `reason` carries the projection's computed explanation.
    case unfamiliarContent(blockNode: String, reason: String)
    /// `abilities.update` is false, a remembered denial holds, or the live/server
    /// check downgraded this session via `becomeReader`.
    case noEditAccess
    /// A newly created server document still has a checkpointed create pending sync.
    case pendingSync
    /// Document is queued for deletion.
    case pendingDelete
    /// Document has an un-migrated classic draft.
    case classicDraft
    /// The session's account is not confirmed yet (a re-login `/users/me/` has not named).
    case accountUnconfirmed
    /// Another account on this device has unsent classic edits here; only it can sync them.
    case anotherAccountsEdits
    /// Document cannot be restored or rendered safely on the native route.
    case preservedUnavailable

    private static let maxTechnicalDetailLength = 48

    private enum UnfamiliarCategory {
        case blockType
        case blockSetting
        case nestedContent
        case unsupportedLink
        case oversizedContent
        case other

        var l10nKey: L10nKey {
            switch self {
            case .blockType: return .native_editor_unfamiliar_category_block_type
            case .blockSetting: return .native_editor_unfamiliar_category_block_setting
            case .nestedContent: return .native_editor_unfamiliar_category_nested_content
            case .unsupportedLink: return .native_editor_unfamiliar_category_link
            case .oversizedContent: return .native_editor_unfamiliar_category_oversized
            case .other: return .native_editor_unfamiliar_category_other
            }
        }
    }

    var icon: MaterialIcon {
        switch self {
        case .unfamiliarContent: return .info
        case .noEditAccess, .accountUnconfirmed, .anotherAccountsEdits: return .lock
        case .pendingSync, .classicDraft: return .sync
        case .pendingDelete: return .delete
        case .preservedUnavailable: return .warning
        }
    }

    /// Concise user-facing note for the read-only notice under the header.
    /// Never includes document text or raw peer-controlled strings.
    @MainActor
    func localizedNote(using loc: LocalizationStore) -> String {
        switch self {
        case .unfamiliarContent(let blockNode, let reason):
            let detail = Self.localizedUnfamiliarDetail(blockNode: blockNode, reason: reason, using: loc)
            return loc.format(.native_editor_read_only_unfamiliar_block, detail)
        case .noEditAccess:
            return loc[.native_editor_read_only_no_access]
        case .pendingSync:
            return loc[.native_editor_read_only_pending_sync]
        case .pendingDelete:
            return loc[.editor_pending_delete]
        case .classicDraft:
            return loc[.native_editor_read_only_classic_draft]
        case .accountUnconfirmed:
            return loc[.editor_read_only_account_unconfirmed]
        case .anotherAccountsEdits:
            return loc[.editor_read_only_another_account]
        case .preservedUnavailable:
            return loc[.native_editor_owned_unavailable_body]
        }
    }

    /// Secondary technical diagnosis line for `.unfamiliarContent`, sanitized to
    /// ASCII `[A-Za-z0-9:._-]` and clipped to 48 characters.
    @MainActor
    func localizedDetailsLine(using loc: LocalizationStore) -> String? {
        guard case .unfamiliarContent(let blockNode, let reason) = self else { return nil }
        let raw: String
        if reason.isEmpty {
            raw = blockNode
        } else if blockNode.isEmpty || reason == blockNode || reason.hasPrefix("\(blockNode):")
            || reason.hasPrefix("unknownNode:\(blockNode)")
        {
            raw = reason
        } else {
            raw = "\(blockNode):\(reason)"
        }
        let sanitized = Self.sanitizeTechnicalDetail(raw)
        guard !sanitized.isEmpty else { return nil }
        return loc.format(.native_editor_read_only_details, sanitized)
    }

    static func sanitizeTechnicalDetail(_ raw: String, maxLength: Int = maxTechnicalDetailLength) -> String {
        guard maxLength > 0 else { return "" }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength))
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            let isASCIILetter = (value >= 0x41 && value <= 0x5A) || (value >= 0x61 && value <= 0x7A)
            let isASCIIDigit = (value >= 0x30 && value <= 0x39)
            let isAllowedPunctuation = scalar == ":" || scalar == "." || scalar == "_" || scalar == "-"
            if isASCIILetter || isASCIIDigit || isAllowedPunctuation {
                scalars.append(scalar)
                if scalars.count == maxLength { break }
            }
        }
        return String(scalars)
    }

    @MainActor
    private static func localizedUnfamiliarDetail(
        blockNode: String, reason: String, using loc: LocalizationStore
    ) -> String {
        let blockLabel =
            knownBlockLabelKey(for: blockNode).map { loc[$0] }
            ?? loc[.native_editor_unfamiliar_unknown_block_type]
        let category = unfamiliarCategory(blockNode: blockNode, reason: reason)
        return loc.format(.native_editor_unfamiliar_detail_format, blockLabel, loc[category.l10nKey])
    }

    private static func unfamiliarCategory(blockNode: String, reason: String) -> UnfamiliarCategory {
        if reason.hasPrefix("unknownNode:") {
            return .blockType
        }
        let prefix = "\(blockNode): "
        let trimmed =
            !blockNode.isEmpty && reason.hasPrefix(prefix)
            ? String(reason.dropFirst(prefix.count))
            : reason
        if trimmed.hasPrefix("unknownNode:") || trimmed == "node" {
            return .blockType
        }
        if trimmed.hasPrefix("prop:") || trimmed.hasPrefix("unknownProp:") {
            return .blockSetting
        }
        switch trimmed {
        case "props", "unsupported prop", "unreadable prop",
            "missing heading level", "invalid heading level", "toggleable heading",
            "missing checkListItem checked", "invalid checkListItem checked",
            "missing emoji",
            "unreadable group attribute", "unreadable table attribute", "unreadable cell attribute",
            "unreadable span", "unreadable colwidth", "unreadable width":
            return .blockSetting
        case "nested blocks", "nested children", "nested media", "nested column group", "nesting":
            return .nestedContent
        case "interlinkingLink", "badLink", "unsupported URL":
            return .unsupportedLink
        case "size", "large table", "large group", "too many columns":
            return .oversizedContent
        default:
            if knownBlockLabelKey(for: blockNode) == nil,
                trimmed.isEmpty || trimmed == blockNode || (blockNode.isEmpty && trimmed == "unknown")
            {
                return .blockType
            }
            return .other
        }
    }

    private static func knownBlockLabelKey(for blockNode: String) -> L10nKey? {
        switch blockNode {
        case "callout": return .native_editor_block_callout
        case "table": return .native_editor_block_table
        case "columnList": return .native_editor_block_columns
        case "heading": return .native_editor_block_heading
        case "paragraph": return .native_editor_block_paragraph
        case "bulletListItem": return .editor_slash_bulleted_list
        case "numberedListItem": return .editor_slash_numbered_list
        case "checkListItem": return .editor_slash_checklist
        case "quote": return .editor_slash_quote
        case "codeBlock": return .editor_slash_code_block
        case "toggleListItem": return .editor_slash_toggle_list
        case "divider": return .editor_slash_divider
        case "image": return .editor_image_a11y
        case "video": return .native_editor_video
        case "audio": return .native_editor_audio
        case "file": return .native_editor_file
        case "pdf": return .native_editor_pdf
        case "mathBlock", "math": return .native_editor_math
        case "diagram": return .native_editor_diagram
        case "pageBreak": return .native_editor_page_break
        default: return nil
        }
    }
}

/// The view session (PR08b): one surface over a `DocumentReplicaSession`,
/// which solely owns the replica. This side holds no `YDoc` or engine: it
/// shows the attach snapshot, applies the session's deliveries in order and
/// posts input through the session's mailbox. A read-only reader made by
/// `inspect` has no replica session at all. One replica session may have
/// several of these surfaces, leased from `NativeSessionRegistry` (PR08c).
@MainActor @Observable
final class NativeEditorSession {
    @ObservationIgnored let replica: DocumentReplicaSession?
    /// PR15: Monotonic diagnostics session identifier.
    @ObservationIgnored let sessionSeq: UInt64
    @ObservationIgnored private let ownsDiagnosticsSession: Bool
    @ObservationIgnored private var pendingOpenStartNs: UInt64?
    @ObservationIgnored private var hasRecordedFirstVisible = false
    @ObservationIgnored private var pendingEditStartNs: UInt64?
    /// The id the replica session knows this surface by.
    let surfaceID: UUID
    let textView: NativeTextView
    let surface: NativeTextSurface
    /// Outline, find and reading position over this surface (PR10b).
    @ObservationIgnored let navigation: NativeDocumentNavigation
    let hasUnsupportedRoot: Bool
    /// Only a fully modeled document with a total Markdown shadow may be
    /// authored: anything else would be written back lossily. Opaque/rich
    /// documents stay in PR01's read-only view until the total shadow exists.
    /// A remote integrate can take it away mid-session (downgrade only): the
    /// surface then stops taking input and shows the unfamiliar-content reason.
    private(set) var canType: Bool
    /// `canType` at construction: a later downgrade never changes it.
    private let openedTypeable: Bool
    /// First unfamiliar block/prop/root reason when `!canType`, if any.
    private(set) var unfamiliarContent: NativeUnfamiliarBlock?
    private(set) var input: NativeInputCoordinator?
    private(set) var scope: ReplicaScope?
    private var hasRecoveryStore = false
    private var saveScheduler: NativeReplicaSaveScheduler?
    private(set) var isClosed = false
    /// The revision the display shows (the last delivery's).
    private(set) var revision: UInt64
    /// Mirrored from deliveries.
    private(set) var state: ReplicaState
    private var recoveries: [ProvisionalRecovery]
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private var drains: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var closing: Task<Void, Never>?
    /// The scope's collaborators (PR10), set when it goes live: the presence
    /// bar and the cursor overlay read it.
    private(set) var awareness: NativeAwarenessController?
    /// Set by `NativeSessionRegistry` for a leased surface: closing detaches
    /// it, and the registry closes the replica after its last surface.
    @ObservationIgnored var release: (() -> Task<Void, Never>)?
    /// A table surface's table (PR11a): its blocks are that table's
    /// paragraphs, one cell shown at a time. Nil for the document.
    private(set) var table: String? {
        didSet { updateEmptyHintEligibility() }
    }
    /// The table's grid, as attached and refreshed after a structure change.
    var grid: TableGrid?
    /// After each delivery is applied (the table editor relays out its grid).
    @ObservationIgnored var onApplied: ((ReplicaDelivery) -> Void)?
    /// A column surface's column and group (PR12a): its blocks are that
    /// column's. Nil for the document.
    private(set) var column: (group: String, id: String)? {
        didSet { updateEmptyHintEligibility() }
    }
    /// A scoped source surface's kind (PR14): `mathBlock`, `diagram`, or inline `math`.
    private(set) var source: NativeSourceKind? {
        didSet { updateEmptyHintEligibility() }
    }
    /// Revision bumped whenever displayed blocks, fold state, or checklist
    /// presentation changes so SwiftUI shells refresh Reading chrome.
    private(set) var presentationRevision: Int = 0
    /// Whether this surface is currently expected to accept writes (updated
    /// synchronously on `enableTyping` / `NativeSessionRegistry.setWritable`
    /// and cleared if the replica downgrades to read-only).
    private(set) var isWritable: Bool = false
    /// Server origin for interlink clipboard plain-text serialization and
    /// same-origin URL paste-interlink.
    @ObservationIgnored private var interlinkingOrigin: String = ""
    /// Armed when the user taps the empty-document body to start writing: once
    /// the seeded paragraph is on screen and `textView` is in a window, focus
    /// `textView` at the start of the first block without stealing focus from a
    /// newly created document's title field.
    @ObservationIgnored private var pendingBodyFocus = false

    private init(
        replica: DocumentReplicaSession?, surfaceID: UUID = UUID(), blocks: [BlockSnapshot], revision: UInt64,
        hasUnsupportedRoot: Bool,
        canType: Bool, unfamiliarContent: NativeUnfamiliarBlock? = nil,
        recoveries: [ProvisionalRecovery], state: ReplicaState
    ) {
        self.replica = replica
        let seq = replica?.diagnosticsSeq ?? NativeEditorDiagnosticsStore.shared.beginSession()
        self.sessionSeq = seq
        self.ownsDiagnosticsSession = (replica == nil)
        self.pendingOpenStartNs =
            NativeEditorDiagnosticsStore.shared.isCollecting ? DispatchTime.now().uptimeNanoseconds : nil
        self.surfaceID = surfaceID
        let view = NativeTextView()
        let surface = NativeTextSurface(blocks: blocks, storage: view.textStorage, traits: view.traitCollection)
        surface.sessionSeq = seq
        // Folding is the surface's view state; the view lays out around it.
        view.blockControls.surface = surface
        // Toggles open collapsed: lay out without their children from the start.
        if surface.hidden.contains(true) { view.blockControls.foldDidChange() }
        self.textView = view
        self.surface = surface
        let navigation = NativeDocumentNavigation(replica: replica, surface: surface, textView: view)
        self.navigation = navigation
        self.hasUnsupportedRoot = hasUnsupportedRoot
        self.canType = canType
        openedTypeable = canType
        self.unfamiliarContent = unfamiliarContent
        self.revision = revision
        self.recoveries = recoveries
        self.state = state
        self.isWritable = state.writable
        surface.surfaceID = surfaceID
        view.onLayout = { [weak navigation, weak self] in
            navigation?.layoutPassed()
            self?.recordLayoutDiagnostics()
            self?.input?.textViewDidLayout()
        }
        view.onFirstVisibleContent = { [weak self] in
            self?.recordFirstVisibleContent()
        }
        view.onBecameFirstResponder = { [weak self] in
            self?.completeTimeToEdit()
        }
        view.onDidMoveToWindow = { [weak self] in
            self?.fulfillPendingBodyFocusIfReady()
        }
        surface.onFoldChange = { [weak view, weak self] in
            view?.blockControls.foldDidChange()
            self?.navigation.foldDidChange()
            self?.presentationRevision &+= 1
        }
    }

    /// Only the root document seeds an empty paragraph, so only it shows the
    /// empty-page hint; a table, column or source surface never does.
    private func updateEmptyHintEligibility() {
        textView.isRootDocumentSurface = table == nil && column == nil && source == nil
    }

    func markOpenStarted(_ startNs: UInt64) {
        guard !hasRecordedFirstVisible, NativeEditorDiagnosticsStore.shared.isCollecting else { return }
        pendingOpenStartNs = startNs
    }

    private func recordFirstVisibleContent() {
        guard !hasRecordedFirstVisible else { return }
        hasRecordedFirstVisible = true
        guard NativeEditorDiagnosticsStore.shared.isCollecting else {
            pendingOpenStartNs = nil
            return
        }
        let startNs = pendingOpenStartNs ?? DispatchTime.now().uptimeNanoseconds
        pendingOpenStartNs = nil
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        NativeEditorDiagnosticsStore.shared.recordDuration(
            .firstVisibleContent, durationMs: elapsedMs, sessionSeq: sessionSeq)
        sampleDiagnosticsSnapshot(steady: true)
    }

    private func recordLayoutDiagnostics() {
        guard NativeEditorDiagnosticsStore.shared.isCollecting, let controls = textView.blockControls else { return }
        let attachmentCount = max(
            controls.visibleAttachmentViews.count,
            controls.attachmentViews.allObjects.filter { $0.superview != nil }.count)
        let controlCount = controls.orderedControlViews.count
        let seq = sessionSeq
        NativeEditorDiagnosticsStore.shared.mutateCounters(sessionSeq: seq) {
            $0.realisedAttachmentViewCount = attachmentCount
            $0.realisedControlViewCount = controlCount
        }
        NativeEditorDiagnosticsStore.shared.sampleMemory(sessionSeq: seq)
    }

    private func completeTimeToEdit() {
        guard NativeEditorDiagnosticsStore.shared.isCollecting, textView.isEditable else {
            pendingEditStartNs = nil
            return
        }
        guard textView.isFirstResponder, let startNs = pendingEditStartNs else { return }
        pendingEditStartNs = nil
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        NativeEditorDiagnosticsStore.shared.recordDuration(
            .timeToEdit, durationMs: elapsedMs, sessionSeq: sessionSeq)
    }

    private func sampleDiagnosticsSnapshot(steady: Bool) {
        guard NativeEditorDiagnosticsStore.shared.isCollecting else { return }
        recordLayoutDiagnostics()
        NativeEditorDiagnosticsStore.shared.sampleMemory(sessionSeq: sessionSeq, steady: steady)
    }

    /// The read-only route (PR01): a one-shot projection, no replica session.
    static func inspect(state: Data, interlinkingOrigin: String? = nil) async throws -> NativeEditorSession {
        readOnly(try await projection(state: state, interlinkingOrigin: interlinkingOrigin))
    }

    /// The state's projection with no surface. A writable open only needs `canType` from it, so
    /// building the read-only surface for that check put a second text view on the main actor on
    /// every first open. Throws when the bytes cannot be read at all.
    static func projection(
        state: Data, interlinkingOrigin: String? = nil
    ) async throws -> DocumentReplicaSession.Inspection {
        try await Task.detached {
            try DocumentReplicaSession.inspect(state: state, interlinkingOrigin: interlinkingOrigin)
        }.value
    }

    /// The read-only surface over an already-decoded projection.
    static func readOnly(_ inspected: DocumentReplicaSession.Inspection) -> NativeEditorSession {
        let session = NativeEditorSession(
            replica: nil, blocks: inspected.blocks, revision: 0, hasUnsupportedRoot: inspected.hasUnsupportedRoot,
            canType: inspected.canType, unfamiliarContent: inspected.unfamiliarContent,
            recoveries: [], state: ReplicaState())
        session.inspectedTables = inspected.tables
        session.inspectedColumns = inspected.columns
        return session
    }

    /// The reader's tables, read once with its projection (PR11a).
    @ObservationIgnored private var inspectedTables: [String: TableGrid] = [:]

    /// Table `blockID`'s grid now: asked of the replica session, or the
    /// reader's own copy.
    func tableGrid(_ blockID: String, full: Bool = false) async -> TableGrid? {
        guard let replica else { return inspectedTables[blockID] }
        return await withCheckedContinuation { done in
            // A refused post answers nil itself (`ReplicaMessage.cancel`).
            replica.mailbox.post(.tableGrid(blockID: blockID, full: full, reply: { done.resume(returning: $0) }))
        }
    }

    /// The clipboard of table `blockID`'s CellSelection (PR11c), read in
    /// mailbox order (after every edit posted before it).
    func tableCopy(
        _ blockID: String, from: TableSlot, to: TableSlot, serverOrigin: String? = nil
    ) async -> TableCopy? {
        guard let replica else { return nil }
        return await withCheckedContinuation { done in
            replica.mailbox.post(
                .tableCopy(
                    blockID: blockID, from: from, to: to, serverOrigin: serverOrigin,
                    reply: { done.resume(returning: $0) }))
        }
    }

    /// An in-memory replica session over `state` (the isolated host and
    /// component tests); `enableTyping` gives it a journal.
    /// `clientID` fixes the author (tests compare bytes); nil picks one.
    static func seed(
        state: Data, clientID: UInt? = nil, gc: Bool = true, interlinkingOrigin: String? = nil,
        hooks: DocumentReplicaSession.Hooks = .init()
    ) async throws -> NativeEditorSession {
        let session = await attach(
            try await DocumentReplicaSession.seed(
                state: state, clientID: clientID, gc: gc, interlinkingOrigin: interlinkingOrigin, hooks: hooks))
        session.interlinkingOrigin = interlinkingOrigin ?? ""
        return session
    }

    /// Offline restoration never rebuilds rich state from a Markdown shadow:
    /// the session replays checkpoint and journal off the main actor. No live
    /// manager or socket is attached.
    static func restore(
        store: ReplicaStore, scope: ReplicaScope, editable: Bool = false,
        hooks: DocumentReplicaSession.Hooks = .init()
    ) async throws -> NativeEditorSession? {
        guard let replica = try await DocumentReplicaSession.restore(store: store, scope: scope, hooks: hooks) else {
            return nil
        }
        let session = await attach(replica, scope: scope)
        if editable { session.enableTyping(persist: DocumentReplicaSession.journal(store: store, scope: scope)) }
        return session
    }

    /// A new surface on `replica`; `scope` names its durable store.
    static func attach(_ replica: DocumentReplicaSession, scope: ReplicaScope? = nil) async -> NativeEditorSession {
        let surfaceID = UUID()
        let attachment = await replica.attach(surfaceID: surfaceID)
        let session = NativeEditorSession(
            replica: replica, surfaceID: surfaceID, blocks: attachment.blocks, revision: attachment.revision,
            hasUnsupportedRoot: attachment.hasUnsupportedRoot, canType: attachment.canType,
            unfamiliarContent: attachment.unfamiliarContent,
            recoveries: attachment.recoveries, state: attachment.state)
        session.scope = scope
        session.interlinkingOrigin = scope?.serverOrigin ?? ""
        session.hasRecoveryStore = scope != nil
        session.consume(attachment.deliveries)
        return session
    }

    /// A table surface over this document's replica (PR11a): table
    /// `blockID`'s paragraphs, typed through the same journal and save
    /// scheduler while this document types. Nil when the table is not a
    /// familiar one (the editor then shows it read-only). Closing it only
    /// detaches it; the document keeps the replica.
    func openTable(_ blockID: String) async -> NativeEditorSession? {
        guard let replica, !isClosed, table == nil else { return nil }
        let surfaceID = UUID()
        guard let attachment = await replica.attach(surfaceID: surfaceID, table: blockID), !isClosed else {
            return nil
        }
        // No recovery entries: those are the document's (`provisional.json` is
        // written by one surface's list).
        let session = NativeEditorSession(
            replica: replica, surfaceID: surfaceID, blocks: attachment.blocks, revision: attachment.revision,
            hasUnsupportedRoot: false, canType: attachment.canType, recoveries: [], state: attachment.state)
        session.table = blockID
        session.grid = attachment.grid
        children.add(session)
        session.scope = scope
        session.interlinkingOrigin = input?.serverOrigin ?? interlinkingOrigin
        session.release = { Task {} }
        session.surface.setFocus([])
        session.textView.isScrollEnabled = false
        session.textView.alwaysBounceVertical = false
        session.textView.textContainerInset = UIEdgeInsets(top: 6, left: 4, bottom: 6, right: 4)
        session.textView.accessibilityIdentifier = "nativeEditor.table.cell"
        session.consume(attachment.deliveries)
        // The table types while the document does (the replica's one journal).
        // A child of a document that opened typeable types only while the replica
        // still says so: a downgrade the parent has not applied (or deferred under
        // a composition) must not enable it. A document whose only non-modeled
        // content is locked preserved cards opens typeable, so its children type
        // too; a non-typeable open never makes the parent's view editable.
        if input != nil, textView.isEditable, session.canType || !openedTypeable {
            session.enableTyping(persist: nil, scheduler: saveScheduler)
            session.setExpectedWritable(isWritable)
        }
        // One clipboard for the document and its cells (tests use a private one).
        if let pasteboard = input?.pasteboard { session.input?.pasteboard = pasteboard }
        // A cell composition's recovery entries are the document's (PR11c):
        // written with its list, shown by it, restored with it.
        if let document = input?.composition, let cell = session.input?.composition {
            let source = UUID()
            cell.forward = { [weak document] in document?.adopt($0, from: source) }
        }
        return session
    }

    /// Column group `blockID` now: asked of the replica session, or the
    /// reader's own copy (PR12a).
    func columnGroup(_ blockID: String) async -> ColumnGroup? {
        guard let replica else { return inspectedColumns[blockID]?.group }
        return await withCheckedContinuation { done in
            replica.mailbox.post(.columnGroup(blockID: blockID, reply: { done.resume(returning: $0) }))
        }
    }

    /// The reader's column groups with each column's blocks, read once with
    /// its projection (PR12a).
    @ObservationIgnored private var inspectedColumns: [String: (group: ColumnGroup, blocks: [[BlockSnapshot]])] = [:]

    /// A column surface over this document's replica (PR12a): column
    /// `columnID` of group `groupID`, typed through the same journal and save
    /// scheduler while this document types. Nil when it is not a column of a
    /// familiar group. A reader gets a read-only surface over its own copy.
    /// Closing it only detaches it; the document keeps the replica.
    func openColumn(group groupID: String, column columnID: String) async -> NativeEditorSession? {
        guard !isClosed, table == nil, column == nil else { return nil }
        guard let replica else {
            guard let inspected = inspectedColumns[groupID],
                let index = inspected.group.columns.firstIndex(where: { $0.id == columnID })
            else { return nil }
            let session = NativeEditorSession(
                replica: nil, blocks: inspected.blocks[index], revision: 0, hasUnsupportedRoot: false, canType: false,
                recoveries: [], state: ReplicaState())
            session.column = (groupID, columnID)
            return session
        }
        let surfaceID = UUID()
        guard let attachment = await replica.attach(surfaceID: surfaceID, group: groupID, column: columnID), !isClosed
        else { return nil }
        // No recovery entries: those are the document's.
        let session = NativeEditorSession(
            replica: replica, surfaceID: surfaceID, blocks: attachment.blocks, revision: attachment.revision,
            hasUnsupportedRoot: false, canType: attachment.canType, recoveries: [], state: attachment.state)
        session.column = (groupID, columnID)
        session.scope = scope
        session.interlinkingOrigin = input?.serverOrigin ?? interlinkingOrigin
        session.release = { Task {} }
        children.add(session)
        session.textView.accessibilityIdentifier = "nativeEditor.column"
        session.consume(attachment.deliveries)
        // The column types while the document does (the replica's one journal).
        // A child of a document that opened typeable types only while the replica
        // still says so: a downgrade the parent has not applied (or deferred under
        // a composition) must not enable it. A document whose only non-modeled
        // content is locked preserved cards opens typeable, so its children type
        // too; a non-typeable open never makes the parent's view editable.
        if input != nil, textView.isEditable, session.canType || !openedTypeable {
            session.enableTyping(persist: nil, scheduler: saveScheduler)
            session.setExpectedWritable(isWritable)
        }
        if let pasteboard = input?.pasteboard { session.input?.pasteboard = pasteboard }
        // A column composition's recovery entries are the document's, as a cell's are (PR11c).
        if let document = input?.composition, let cell = session.input?.composition {
            let source = UUID()
            cell.forward = { [weak document] in document?.adopt($0, from: source) }
        }
        return session
    }

    /// A focused source surface over a `mathBlock`, `diagram`, or inline `<math>`
    /// chip (PR14). Settles any pending mailbox command on this surface before
    /// attaching so newly inserted slash items resolve immediately.
    func openSource(_ request: NativeSourceRequest) async -> NativeEditorSession? {
        guard !isClosed, source == nil else { return nil }
        guard let replica else {
            return openInspectedSource(request)
        }
        // A slash command posted just before opening runs asynchronously in the
        // replica mailbox; draining first ensures the new target exists in Yjs.
        await settle()
        guard !isClosed else { return nil }
        let surfaceID = UUID()
        let attachment: DocumentReplicaSession.Attachment?
        switch request {
        case .block(let blockID):
            attachment = await replica.attach(surfaceID: surfaceID, source: .block(id: blockID))
        case .inlineMath(let blockID, let utf16Offset):
            attachment = await replica.attach(surfaceID: surfaceID, inlineMathIn: blockID, utf16Offset: utf16Offset)
        }
        guard let attachment, let sourceKind = attachment.sourceKind, !isClosed else { return nil }
        let session = NativeEditorSession(
            replica: replica, surfaceID: surfaceID, blocks: attachment.blocks, revision: attachment.revision,
            hasUnsupportedRoot: false, canType: attachment.canType, recoveries: [], state: attachment.state)
        session.source = sourceKind
        session.scope = scope
        session.interlinkingOrigin = input?.serverOrigin ?? interlinkingOrigin
        session.release = { Task {} }
        children.add(session)
        Self.configureSourceTextView(session.textView)
        session.consume(attachment.deliveries)
        // A child of a document that opened typeable types only while the replica
        // still says so: a downgrade the parent has not applied (or deferred under
        // a composition) must not enable it. A document whose only non-modeled
        // content is locked preserved cards opens typeable, so its children type
        // too; a non-typeable open never makes the parent's view editable.
        if input != nil, textView.isEditable, session.canType || !openedTypeable {
            session.enableTyping(persist: nil, scheduler: saveScheduler)
            session.setExpectedWritable(isWritable)
        }
        if let pasteboard = input?.pasteboard { session.input?.pasteboard = pasteboard }
        session.input?.sourceKind = sourceKind
        if let parent = input?.composition, let child = session.input?.composition {
            let forwardID = UUID()
            child.forward = { [weak parent] in parent?.adopt($0, from: forwardID) }
        }
        return session
    }

    private func openInspectedSource(_ request: NativeSourceRequest) -> NativeEditorSession? {
        let columnBlocks = inspectedColumns.values.flatMap(\.blocks).flatMap { $0 }
        let tableBlocks = inspectedTables.flatMap { tableID, grid in
            grid.rows.flatMap { row in
                row.flatMap { cell in
                    cell.paragraphs.map { para in
                        BlockSnapshot(
                            id: TableGrid.paragraphID(table: tableID, item: para.itemID),
                            node: "paragraph", props: [], runs: para.runs, isOpaque: false)
                    }
                }
            }
        }
        let allBlocks = surface.blocks + columnBlocks + tableBlocks
        switch request {
        case .block(let blockID):
            guard let block = allBlocks.first(where: { $0.id == blockID }),
                !block.isOpaque,
                case .source(let node, _, _) = block.preview
            else { return nil }
            let kind: NativeSourceKind = node == SourceBlock.mathBlock ? .mathBlock : .diagram
            let text = block.runs.map(\.text).joined()
            guard SourceBlock.isEditableSource(text, node: node) else { return nil }
            let snapshot = BlockSnapshot(
                id: blockID, node: "codeBlock", props: [],
                runs: text.isEmpty ? [] : [InlineRun(text)], isOpaque: false)
            let session = NativeEditorSession(
                replica: nil, blocks: [snapshot], revision: 0, hasUnsupportedRoot: false, canType: false,
                recoveries: [], state: ReplicaState())
            session.source = kind
            Self.configureSourceTextView(session.textView)
            return session
        case .inlineMath(let blockID, let utf16Offset):
            guard let block = allBlocks.first(where: { $0.id == blockID }) else { return nil }
            var cursor = 0
            for run in block.runs {
                if cursor == utf16Offset, case .math(let src)? = run.inlineObject {
                    guard SourceBlock.isEditableSource(src, node: NativeInlineObject.mathNodeName) else {
                        return nil
                    }
                    let snapshot = BlockSnapshot(
                        id: blockID, node: "paragraph", props: [],
                        runs: src.isEmpty ? [] : [InlineRun(src)], isOpaque: false)
                    let session = NativeEditorSession(
                        replica: nil, blocks: [snapshot], revision: 0, hasUnsupportedRoot: false, canType: false,
                        recoveries: [], state: ReplicaState())
                    session.source = .inlineMath
                    Self.configureSourceTextView(session.textView)
                    return session
                }
                cursor += run.text.utf16.count
            }
            return nil
        }
    }

    private static func configureSourceTextView(_ textView: NativeTextView) {
        textView.accessibilityIdentifier = "nativeEditor.source.text"
        textView.blockControls.showsCodeLanguage = false
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.autocapitalizationType = .none
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
    }

    /// The delivery consumer: every delivery, in order, on the main actor.
    private func consume(_ deliveries: AsyncStream<ReplicaDelivery>) {
        consumer = Task { [weak self] in
            for await delivery in deliveries {
                guard let self else { return }
                self.apply(delivery)
            }
            self?.didFinishDeliveries()
        }
    }

    /// Where block `blockID` is, read in mailbox order anywhere in the
    /// document (PR13b): `.some(nil)` when no block has that id, nil when
    /// nothing answered (no replica, closed, a full mailbox).
    func mediaLocation(_ blockID: String) async -> MediaLocation?? {
        guard let replica, !isClosed else { return nil }
        return await withCheckedContinuation { done in
            replica.mailbox.post(.mediaLocation(blockID: blockID, reply: { done.resume(returning: $0) }))
        }
    }

    /// A headless surface's command (PR13b, no input coordinator): posted as a
    /// barrier at the revision shown, answered by its result; nil when it could
    /// not be posted or the session ended first.
    func post(_ kind: NativeEditCommand.Kind, blockID: String) async -> ReplicaResult? {
        guard let replica, !isClosed, input == nil else { return nil }
        let command = NativeEditCommand(id: UUID(), baseRevision: revision, blockID: blockID, kind: kind)
        return await withCheckedContinuation { done in
            results[command.id] = done
            let posted = replica.mailbox.post(
                .command(
                    ReplicaCommand(
                        surfaceID: surfaceID, epoch: headlessEpoch, predicted: false, command: command,
                        undoBefore: true, undoAfter: true)))
            if !posted { results.removeValue(forKey: command.id)?.resume(returning: nil) }
        }
    }

    @ObservationIgnored private var results: [UUID: CheckedContinuation<ReplicaResult?, Never>] = [:]
    /// A surface without input's epoch (review X8): a resync's reset moves it.
    @ObservationIgnored private var headlessEpoch: UInt64 = 0

    /// Paints `awareness`'s peers over this surface (PR10).
    func showAwareness(_ awareness: NativeAwarenessController) {
        self.awareness = awareness
        textView.cursorOverlay.surface = surface
        awareness.addView(textView)
    }

    /// Tests: sees every delivery before it is applied.
    @ObservationIgnored var onDelivery: ((ReplicaDelivery) -> Void)?

    private func apply(_ delivery: ReplicaDelivery) {
        onDelivery?(delivery)
        if delivery.resync == .requested {
            // The bound was reached: ask for the reset (PR08c).
            if let input { input.requestResync() } else { replica?.mailbox.post(.resync(surfaceID: surfaceID)) }
            return
        }
        if let typability = delivery.typability {
            canType = typability.canType
            unfamiliarContent = typability.unfamiliarContent
            if !typability.canType {
                // A peer brought in content this editor cannot author: stop
                // taking input, with the same reason an open of such a
                // document shows. What was journaled before still saves. The
                // input makes the view read-only itself, after any composition.
                input?.stopForUnfamiliarContent()
            }
        }
        let wasWritable = state.writable
        state = delivery.state
        if state.writable {
            isWritable = true
        } else if wasWritable {
            isWritable = false
            textView.setNeedsLayout()
        }
        if let input {
            input.apply(delivery)
            // The replica turned read-only (a reader answer): the view stops
            // taking input, so nothing typed looks accepted.
            if wasWritable, !state.writable { textView.isEditable = false }
            if !state.writable || state.frozen || state.detached || !canType { pendingBodyFocus = false }
        } else {
            if case .reset(let epoch) = delivery.resync { headlessEpoch = epoch }
            if case .invalidated(let epoch, _)? = delivery.result { headlessEpoch = epoch }
            for event in delivery.events {
                switch event {
                case .patch(let patch, let settled): surface.applyPatch(patch, settled: settled)
                case .compositionDeferred: break
                }
            }
        }
        revision = delivery.revision
        if delivery.events.contains(where: { if case .patch = $0 { true } else { false } }) {
            awareness?.documentChanged()
            navigation.documentChanged()
            presentationRevision &+= 1
        }
        if let token = delivery.drained { drains.removeValue(forKey: token)?.resume() }
        if let result = delivery.result, let id = result.commandID {
            results.removeValue(forKey: id)?.resume(returning: result)
        }
        fulfillPendingBodyFocusIfReady()
        onApplied?(delivery)
    }

    /// The session closed: everything posted before the close was journaled
    /// and delivered, so a save scheduled by a late append is handed over now.
    private func didFinishDeliveries() {
        for drain in drains.values { drain.resume() }
        drains = [:]
        for result in results.values { result.resume(returning: nil) }
        results = [:]
        input?.detach()
        input = nil
        saveScheduler?.flush()
        // A leased surface's scheduler is shared with the scope's other surfaces.
        if release == nil { saveScheduler?.cancel() }
        saveScheduler = nil
    }

    /// `persist` is the journal the session appends every local command to
    /// (nil when the registry installed it for the replica already);
    /// `scheduler` is retained so a debounced save outlives the keystroke that
    /// armed it, and is called only once a command is journaled. The
    /// production open route additionally requires `canType`; a document whose
    /// only non-modeled content is locked preserved cards or `.lossy` blocks
    /// (styled-only or locked text) is typeable, and input refuses the cards
    /// themselves, merges into or out of any `.lossy` block, and structural
    /// edits of a locked text block.
    func enableTyping(
        persist: DocumentReplicaSession.Journal?, scheduler: NativeReplicaSaveScheduler? = nil
    ) {
        guard let replica, !isClosed, !hasUnsupportedRoot, input == nil else { return }
        saveScheduler = scheduler
        if let persist {
            replica.mailbox.post(.setWritable(persist))
            setExpectedWritable(true)
        }
        let input = NativeInputCoordinator(
            replica: replica, surfaceID: surfaceID, revision: revision, surface: surface, view: textView,
            recoveries: recoveries, hasRecoveryStore: hasRecoveryStore)
        input.session = self
        let resolvedOrigin =
            interlinkingOrigin.isEmpty
            ? (scope?.serverOrigin ?? textView.blockControls.serverOrigin) : interlinkingOrigin
        input.serverOrigin = resolvedOrigin
        input.onJournaled = { [weak scheduler] in scheduler?.schedule() }
        self.input = input
    }

    /// Journal bytes not yet handed to the coordinator. They are durable on
    /// this device: the view offers Save while online, never reports them as synced.
    var hasPendingSave: Bool { saveScheduler?.hasPendingSave ?? false }

    /// Flush a debounced save now (background, close, a tap on the status).
    func flushPendingSave() {
        saveScheduler?.flush()
    }

    /// This surface's save hand-over, with its own page's title: the scheduler is shared.
    @ObservationIgnored var titleEnqueue: (() throws -> Bool)?

    /// Schedule the native replica save after a title edit.
    func scheduleTitleSave() {
        saveScheduler?.scheduleTitle(from: surfaceID, enqueue: titleEnqueue)
    }

    func setExpectedWritable(_ writable: Bool) {
        isWritable = writable
        if !writable {
            pendingBodyFocus = false
            textView.isEditable = false
        }
        textView.setNeedsLayout()
    }

    var hasPendingBodyFocus: Bool { pendingBodyFocus }

    /// Arms a one-shot focus request for `textView` once it is editable and in
    /// a window (a tap on an empty body, Return in the title). Does nothing if
    /// editing has not actually begun. Returns whether the body has the caret now.
    @discardableResult
    func requestBodyFocusWhenReady() -> Bool {
        guard textView.isEditable else {
            pendingBodyFocus = false
            return false
        }
        pendingBodyFocus = true
        fulfillPendingBodyFocusIfReady()
        return textView.isFirstResponder
    }

    private func fulfillPendingBodyFocusIfReady() {
        guard pendingBodyFocus, textView.isEditable, textView.window != nil else { return }
        pendingBodyFocus = false
        // Read before focusing: becoming first responder may scroll to the old selection.
        let topBlockID = textView.topVisibleBlockID()
        if !textView.isFirstResponder {
            _ = textView.becomeFirstResponder()
        }
        input?.placeCaretInFirstVisibleBlock(from: topBlockID)
    }

    /// Switches this surface between Reading and Editing mode without tearing
    /// down its `NativeInputCoordinator`.
    func setEditing(_ editing: Bool) {
        if editing {
            guard let input, !input.isFrozen, !input.isDetached, isWritable else {
                pendingBodyFocus = false
                textView.isEditable = false
                return
            }
            let collecting = NativeEditorDiagnosticsStore.shared.isCollecting
            if collecting, pendingEditStartNs == nil {
                pendingEditStartNs = DispatchTime.now().uptimeNanoseconds
            }
            textView.isEditable = true
            input.refreshSelectionMarks()
            fulfillPendingBodyFocusIfReady()
            if collecting, textView.isFirstResponder {
                completeTimeToEdit()
            }
        } else {
            pendingEditStartNs = nil
            pendingBodyFocus = false
            if textView.markedTextRange != nil {
                textView.unmarkText()
            }
            flushPendingSave()
            if textView.isFirstResponder {
                textView.resignFirstResponder()
            }
            textView.isEditable = false
            input?.endEditingMode()
        }
    }

    /// Updates local Reading-mode checklist hiding without writing Yjs state.
    ///
    /// `keepsReadingPlace`: rows arriving above the reader (entering editing, which shows every
    /// block again) do not shift the text under them.
    @discardableResult
    func setChecklistPresentation(
        hidesCompleted: Bool, settlingIDs: Set<String>, keepsReadingPlace: Bool = false
    ) -> Bool {
        let place = keepsReadingPlace ? textView.readingPlace() : nil
        // `surface.onFoldChange` advances `presentationRevision` when `changed` is true.
        let changed = surface.setChecklistPresentation(hidesCompleted: hidesCompleted, settlingIDs: settlingIDs)
        if changed, let place { textView.restore(place, surface: surface) }
        // Even when the page looks the same: an item in a folded toggle was not drawn either way.
        navigation.hiddenItemsChanged()
        return changed
    }

    /// A capture that cannot be prepared leaves durable journal bytes nothing
    /// can send. Stop authoring rather than growing an unsendable journal.
    func freezeAuthoring() {
        input?.stopAfterStorageFailure()
        // The table and column surfaces this document opened share its journal (PR12a).
        for child in children.allObjects { child.freezeAuthoring() }
    }

    /// The table and column surfaces this document opened, while they live.
    @ObservationIgnored private let children = NSHashTable<NativeEditorSession>.weakObjects()

    /// This surface or one it opened holds typing that has not reached the journal.
    var hasUnsettledInput: Bool {
        input?.hasUnsettledInput == true || children.allObjects.contains { $0.hasUnsettledInput }
    }

    /// The document screen's uploads (`makeMediaUploads`): bytes still being prepared are unsent work.
    @ObservationIgnored private(set) weak var mediaUploads: NativeMediaUploads?

    /// The document screen's uploads for this session, which it holds; the session only looks at
    /// them. `uploadsToServer` false: a page only this device knows, which cannot upload.
    func makeMediaUploads(uploadsToServer: Bool, queue: DocumentSaveCoordinator) -> NativeMediaUploads {
        let uploads = NativeMediaUploads(scope: uploadsToServer ? scope : nil, queue: queue)
        mediaUploads = uploads
        return uploads
    }

    /// Reconnect fetches merge into the same owner. The session journals the
    /// new server bytes before any resulting patch is delivered.
    func integrateServerState(_ state: Data) async throws {
        guard let replica, !isClosed else { throw ReplicaSaveError.invalidScope }
        let token = NativeEditorDiagnosticsStore.shared.beginInterval(.remoteMerge)
        defer {
            NativeEditorDiagnosticsStore.shared.endInterval(
                .remoteMerge, token: token, sessionSeq: sessionSeq, byteCount: state.count)
        }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            replica.mailbox.post(.integrate(state, reply: { done.resume(with: $0) }))
        }
        // Its delivery precedes nothing else this caller awaits on.
        await settle()
    }

    /// Returns once every message posted before it was handled and its
    /// delivery applied, including keys held behind a barrier. False when work
    /// was still in flight after `maxRounds` drains (tests fail on it).
    @discardableResult
    func settle(maxRounds: Int = 64) async -> Bool {
        for _ in 0..<maxRounds {
            await drainOnce()
            guard input?.hasInFlightWork == true else { return true }
        }
        return input?.hasInFlightWork != true
    }

    private func drainOnce() async {
        guard let replica, !isClosed else { return }
        let token = UUID()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            drains[token] = done
            if !replica.mailbox.post(.drain(surfaceID: surfaceID, token: token)) {
                drains.removeValue(forKey: token)?.resume()
            }
        }
    }

    /// Ends the session: any debounced save is handed to the coordinator (the
    /// scheduler reads the durable store, not the graph), the view stops
    /// editing, and the replica session closes after every message already
    /// posted (a leased surface detaches; the registry closes the replica
    /// after its last surface). The returned task completes once it has.
    @discardableResult
    func close() -> Task<Void, Never> {
        if let closing { return closing }
        isClosed = true
        pendingBodyFocus = false
        sampleDiagnosticsSnapshot(steady: true)
        if ownsDiagnosticsSession {
            NativeEditorDiagnosticsStore.shared.endSession(sessionSeq)
        }
        // What is journaled already is handed over now; appends still queued
        // schedule their save as their results arrive, flushed when the
        // deliveries end (`didFinishDeliveries`).
        saveScheduler?.flush()
        textView.isEditable = false
        textView.delegate = nil
        textView.inputCoordinator = nil
        guard let replica else {
            input?.detach()
            input = nil
            closing = Task {}
            return closing!
        }
        let closed: Task<Void, Never>
        if let release {
            replica.mailbox.post(.detach(surfaceID: surfaceID))
            closed = release()
        } else {
            replica.mailbox.post(.close)
            closed = Task { await replica.waitUntilClosed() }
        }
        let task = Task { [consumer] in
            await closed.value
            await consumer?.value
        }
        closing = task
        return task
    }

    isolated deinit {
        guard !isClosed, let replica else { return }
        if release != nil {
            replica.mailbox.post(.detach(surfaceID: surfaceID))
        } else {
            replica.mailbox.post(.close)
        }
    }
}
