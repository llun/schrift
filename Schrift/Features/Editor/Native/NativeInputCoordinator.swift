import Observation
import UIKit
import UniformTypeIdentifiers

/// Ordinary input is intercepted before UIKit changes storage; returning false
/// prevents UIKit from applying the same edit a second time.
///
/// **Option A (PR08b).** The replica lives in `DocumentReplicaSession`, off the
/// main actor. Same-block typing is predicted: shown at once
/// (`NativeTextSurface.predict`) and posted, then journaled a few milliseconds
/// later in order; its echo confirms it. Every other command is a barrier,
/// shown when its result arrives; keys typed meanwhile are held as intents
/// and replayed. A barrier that meets a change this surface had not seen is
/// retried once. A failed append, or an invalidated epoch, rolls the display
/// back to canonical and turns the dropped text into a recovery entry.
///
/// Marked text (IME) is different: UIKit owns the provisional range in storage
/// for the whole composition, so `NativeCompositionSession` freezes the surface
/// and commits once. Offset-based commands are refused while it is active,
/// because document-wide UIKit offsets are stale until reconciliation.
@MainActor @Observable
final class NativeInputCoordinator: NSObject, UITextViewDelegate {
    /// How many predicted keystrokes may wait for their journal append; more
    /// keys are held as intents.
    static let maxPendingTyping = 32
    /// How many held keys a surface keeps; more show `native_editor_input_busy`.
    static let maxIntents = 64

    private let replica: DocumentReplicaSession
    let surfaceID: UUID
    private let surface: NativeTextSurface
    private weak var view: NativeTextView?
    let composition: NativeCompositionSession
    /// The revision the canonical display shows (the last delivery's).
    private(set) var canonicalRevision: UInt64
    /// Mirrored from deliveries: authoring stopped (a failed append, an
    /// unjournaled transaction or a full mailbox) or the session closed.
    private(set) var isFrozen = false
    private(set) var isDetached = false
    /// The surface's epoch in the session: commands of an older one are dropped.
    private var epoch: UInt64 = 0
    /// Called once a command's bytes are journaled (the save scheduler).
    @ObservationIgnored var onJournaled: () -> Void = {}
    /// Called when authoring stops for a storage reason.
    @ObservationIgnored var onFrozen: () -> Void = {}

    /// The barrier in flight: displayed on its result.
    private struct Barrier {
        enum Placement {
            /// The engine's caret.
            case caret
            /// This selection, unchanged.
            case keeping(NSRange)
            /// The same offsets in a block that moved.
            case remapping(blockID: String, offset: Int, length: Int)
            /// A caret at this document offset (a barrier replacement).
            case at(Int)
            /// The selection the history step restored.
            case history
            /// Leave the selection untouched (used when toggling checkboxes while read-only).
            case none
        }
        let id: UUID
        let refusal: L10nKey?
        let placement: Placement
        /// Re-derives the action from the current display once, for `.stale`.
        let retry: (() -> Bool)?
        /// The selection the action was taken from, for an action whose retry
        /// reads the selection: the retry runs against it (moved through what
        /// was shown since), not one made meanwhile. Nil for an action on its
        /// own target (a history step, a block's props, a mapped range).
        let origin: BlockRange?
        /// A move or a join, which may take the caret's block to another
        /// column (PR12c); a column or table command never does.
        var movesBlock = false
        /// A drag-drop `.moveBlock` barrier; keeps a new drag from starting until settled.
        var isDragMove = false
        /// An empty-document `.seedEmptyParagraph` barrier.
        var isSeed = false
        /// Scoped source surface to open once the command has actually applied (PR14).
        var requestedSource: NativeSourceRequest? = nil
        /// Invoked once when the barrier settles (`true` on `.applied`, `false`
        /// when refused, invalidated, failed, or an unretried `.stale`).
        var onSettled: ((Bool) -> Void)? = nil
    }
    @ObservationIgnored private var barrier: Barrier?
    /// What the deliveries since the barrier was posted showed: a retry and a
    /// selection the user made meanwhile are mapped through it.
    @ObservationIgnored private var barrierShown: [Shown] = []
    /// Deliveries that arrived while a composition owned the view, in order.
    @ObservationIgnored private var queued: [ReplicaDelivery] = []
    /// Stale answers wait for the end of their drain, so a retry runs on the
    /// display (and base revision) every queued delivery has reached.
    @ObservationIgnored private var staleAfterDrain: [UUID] = []
    /// A storage failure while a composition owned the view, applied after it.
    @ObservationIgnored private var failsAfterComposition = false
    /// An unfamiliar-content stop while a composition owned the view, applied after it.
    @ObservationIgnored private var stopsForUnfamiliarContent = false
    /// Resyncs asked for whose reset has not arrived (PR08c). Until it does,
    /// arriving deliveries lose their patches (the reset shows them), nothing
    /// is applied, and keys are held.
    @ObservationIgnored private var resyncsAsked = 0
    /// Composition cancels the session has not answered. Keys wait: the answer rebuilds the block,
    /// and a key predicted in it meanwhile is a conflict that held every later key for good.
    @ObservationIgnored private var unansweredCancels = 0
    /// A reset is on its way or queued: keys wait for it.
    private var awaitsReset: Bool { resyncsAsked > 0 || queued.contains { $0.resync != nil } }
    /// Marked text owns the view: storage and its offsets are UIKit's.
    var compositionOwnsView: Bool { composition.isActive || view?.markedTextRange != nil }
    /// A selection the user made while the barrier was in flight, and how many
    /// of `barrierShown`'s deliveries it had already seen: it wins over wherever
    /// the barrier would put the selection.
    @ObservationIgnored private var userSelection: (anchors: BlockRange, seen: Int)?
    /// What one delivery showed: text deltas per block, and the blocks it
    /// rebuilt or removed (offsets there cannot be mapped), or a reset.
    private struct Shown {
        var deltas: [(blockID: String, deltas: [TextDelta])]
        var replaced: Set<String>
        /// The rebuilt blocks whose text changed.
        var retexted: Set<String> = []
        var reset: Bool
    }
    private typealias BlockRange = (start: (String, Int), end: (String, Int))
    /// A key or drag-drop move held while a barrier is in flight (internal so
    /// a column a block moved into can adopt held keys, PR12c).
    enum Intent {
        case insert(String)
        case deleteBackward
        case moveBlock(id: String, destination: NativeMoveDestination, onSettled: ((Bool) -> Void)?)
    }
    @ObservationIgnored private var intents: [Intent] = []
    /// Editing ended with input still in flight: a step, or keys held behind one (see
    /// `whileFinishingInputAfterEditing`).
    @ObservationIgnored private var finishesInputAfterEditing = false
    /// Body focus asked to seed an empty document while input was busy or resetting.
    @ObservationIgnored private var pendingSeed = false
    /// Blocks whose predictions the session refused: typing there is a barrier.
    @ObservationIgnored private var barrierOnly: Set<String> = []
    private enum PendingShortcutKind {
        case block
        case inlineMark
    }
    /// A typed space or inline-mark delimiter that took the barrier path: its
    /// markdown shortcut check runs once that barrier settles, when the surface
    /// finally shows it.
    @ObservationIgnored private var pendingShortcutCheck: (blockID: String, barrierID: UUID, kind: PendingShortcutKind)?
    /// Block-menu availability by (block, structural revision), from the session.
    private var availability: [String: (revision: UInt64, actions: [NativeBlockAction])] = [:]
    @ObservationIgnored private var requestedAvailability: Set<String> = []
    /// Bumped by every delivery with a non-text change: block-menu answers are
    /// keyed by it, since typing never changes what the menu offers.
    @ObservationIgnored private var structureRevision: UInt64 = 0
    /// Copies waiting for their lossless payload.
    @ObservationIgnored private var pendingCopies: [UUID: PendingCopy] = [:]
    /// The last command posted (a cut's delete).
    @ObservationIgnored private var lastCommandID: UUID?
    /// Tests: false once any command posted since `resetOutcome` was refused,
    /// went stale twice, was invalidated or failed.
    @ObservationIgnored private(set) var lastOutcome: Bool?
    /// Directed relative selection: published on every UIKit change and
    /// restored after each peer patch or rebuild.
    @ObservationIgnored let selection: NativeSelectionCoordinator
    /// The general pasteboard; tests use a uniquely named one.
    @ObservationIgnored var pasteboard: UIPasteboard = .general
    /// Origin used to recognize same-origin document links on paste and format
    /// interlink plain text when copying.
    @ObservationIgnored var serverOrigin: String = ""
    /// Owning editor session (root or column) for queued media uploads.
    @ObservationIgnored weak var session: NativeEditorSession?
    /// Durable PR13b media upload coordinator for dropped/pasted media.
    @ObservationIgnored var mediaUploads: NativeMediaUploads?
    /// VoiceOver's confirmation that a block moved, said only once the engine took the move.
    /// The same route the drag's drop announcements take; tests collect instead.
    @ObservationIgnored var postAnnouncement: (String) -> Void = { message in
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    /// An edit of the user's reached the journal: the session saves, and "Couldn't upload" goes, as
    /// this editor's own notice goes with the next edit (in a column too: it shares the uploads).
    private func didJournal() {
        onJournaled()
        mediaUploads?.clearFailure()
    }
    /// Invoked right before a drop applies so multi-column hosts activate the target column.
    @ObservationIgnored var onMediaDropActivate: (() -> Void)?
    /// An unpredicted IME composition commit (on a block containing inline
    /// objects) waiting for `.composition(.committed)` / `.reset` / `.invalidated`.
    @ObservationIgnored private var pendingCompositionCommit: (id: UUID, blockID: String, text: String)?
    private(set) var noticeKey: L10nKey?
    /// What the formatting bar shows: the marks every selected character
    /// carries, or at a caret the marks typing there would carry.
    private(set) var activeMarks: [TextMark] = []
    /// Whether marks, colours and links apply here: not inside a code block.
    private(set) var takesMarks = true
    private(set) var caretStyle: CaretStyle?
    /// The slash command at the caret (the text after "/" in a paragraph that
    /// is only that command), which `NativeEditorView` shows the menu for.
    private(set) var slashMenuQuery: String?
    /// The "/query" token the menu's choice removes: from the paragraph's
    /// start to the caret. Text after the caret is the user's and stays.
    @ObservationIgnored private var slashToken: Range<Int>?
    @ObservationIgnored private var slashBlockID: String?
    /// Localized title resolver for slash-menu filtering (wired by the host view).
    @ObservationIgnored var slashTitle: (@MainActor (L10nKey) -> String)?
    private struct SlashMenuHighlight: Equatable {
        let blockID: String
        let query: String
        let index: Int
    }
    private var dismissedSlashBlockID: String?
    private var slashMenuHighlight: SlashMenuHighlight?
    /// Shared page-link & mention candidate source across document, column, and
    /// table native editors (PR13c2).
    @ObservationIgnored var inlinePickerSource: NativeInlinePickerSource? {
        didSet { refreshInlinePicker() }
    }
    struct ActiveInlineTrigger: Equatable {
        let blockID: String
        let trigger: NativeInlineTrigger

        var key: InlineTriggerKey {
            InlineTriggerKey(blockID: blockID, kind: trigger.kind, anchor: trigger.anchor)
        }
    }
    private struct SlashPageLinkSession: Equatable {
        let blockID: String
        var anchor: Int
    }
    private struct InlinePickerHighlight: Equatable {
        let key: InlineTriggerKey
        let query: String
        let index: Int
    }
    private(set) var activeInlineTrigger: ActiveInlineTrigger?
    private var slashPageLinkSession: SlashPageLinkSession?
    @ObservationIgnored private var pendingSlashPageLink: (commandID: UUID, blockID: String, anchor: Int)?
    private var dismissedInlineTrigger: InlineTriggerKey?
    private var inlinePickerHighlight: InlinePickerHighlight?
    private var isEditingBlurred = false
    /// A toggle at a caret (ProseMirror's stored marks): the marks the next
    /// typed text carries. Nothing is written until text is typed, and a
    /// selection change drops it.
    @ObservationIgnored private var pendingTypingMarks: [TextMark]?
    /// PR15: Key/command entry timestamps (nanoseconds) for end-to-end `inputToDisplay`.
    @ObservationIgnored private var pendingInputStarts: [UUID: UInt64] = [:]
    /// The active keyboard's language; a seam so tests can stand in for a
    /// composing keyboard the simulator may not have.
    @ObservationIgnored var inputLanguage: () -> String? = { nil }
    /// A single character a composing keyboard was allowed to write itself.
    /// It either starts marked text, arrives through `insertText`, or is
    /// written straight to storage (space, digits, punctuation), which
    /// `textViewDidChange` turns into an ordinary command.
    @ObservationIgnored private var directInsertion: (range: NSRange, text: String)?
    /// The last caret UIKit reported, so a caret moving into folded content
    /// keeps its direction past it.
    @ObservationIgnored private var lastCaret: Int?
    /// The session's collaborative undo history (PR07b), destroyed with it.
    @ObservationIgnored let history: NativeUndoManager
    /// Where the last typing command left the caret. Typing anywhere else (a
    /// tap, an arrow key) starts a new undo step.
    @ObservationIgnored private var typingCaret: NSRange?

    init(
        replica: DocumentReplicaSession, surfaceID: UUID, revision: UInt64, surface: NativeTextSurface,
        view: NativeTextView, recoveries: [ProvisionalRecovery] = [], hasRecoveryStore: Bool = false
    ) {
        self.replica = replica
        self.surfaceID = surfaceID
        self.canonicalRevision = revision
        self.surface = surface
        self.view = view
        let mailbox = replica.mailbox
        var stop: () -> Void = {}
        var cancel: () -> Void = {}
        var base: () -> UInt64 = { revision }
        var canAuthor: () -> Bool = { true }
        var currentEpoch: () -> UInt64 = { 0 }
        self.composition = NativeCompositionSession(
            surface: surface, view: view,
            port: NativeCompositionSession.Port(
                begin: { blockID, range in
                    let posted = mailbox.post(
                        .compositionBegin(
                            surfaceID: surfaceID, epoch: currentEpoch(), baseRevision: base(), blockID: blockID,
                            range: range))
                    if !posted { stop() }
                    return posted
                },
                cancel: { cancel() },
                writeRecoveries: { mailbox.post(.writeProvisional($0)) }),
            recoveries: recoveries, hasRecoveryStore: hasRecoveryStore, canAuthor: { canAuthor() })
        var postSelection: (UInt64, EditorSelection?) -> Void = { _, _ in }
        self.selection = NativeSelectionCoordinator(surface: surface, view: view) { postSelection($0, $1) }
        self.history = NativeUndoManager()
        super.init()
        stop = { [weak self] in self?.stopAfterStorageFailure() }
        cancel = { [weak self] in _ = self?.post(.compositionCancel(surfaceID: surfaceID)) }
        currentEpoch = { [weak self] in self?.epoch ?? 0 }
        base = { [weak self] in self?.canonicalRevision ?? revision }
        canAuthor = { [weak self] in self.map { !$0.isFrozen && !$0.isDetached } ?? false }
        postSelection = { [weak self] seq, selection in
            guard let self else { return }
            _ = self.post(
                .select(surfaceID: surfaceID, seq: seq, baseRevision: self.canonicalRevision, selection))
        }
        history.system.input = self
        surface.surfaceID = surfaceID
        surface.onPatchApplied = { [weak self] patch in
            // The editor's own commands place their caret themselves.
            if patch.nativeCommand?.surfaceID != surfaceID { self?.needsRestore = true }
            self?.view?.blockDragController?.reconcileAfterSurfaceChange()
        }
        // A fold sends no selection change; the caret must not stay in what it hid.
        let relayout = surface.onFoldChange
        surface.onFoldChange = { [weak self] in
            relayout?()
            // A peer patch may have edited storage just before this fold callback.
            self?.asOneKeyboardChange { self?.keepSelectionVisible() }
            self?.view?.blockDragController?.reconcileAfterSurfaceChange()
        }
        inputLanguage = { [weak view] in view?.textInputMode?.primaryLanguage }
        view.delegate = self
        view.inputCoordinator = self
        view.isEditable = true
        view.allowsEditingTextAttributes = false
        refreshSelectionMarks()
        view.blockDragController?.updateHandle()
    }

    // MARK: - Table cells (PR11a)

    /// Where a table key moves the active cell (BlockNote 0.56 `TableExtension`).
    enum TableMove {
        /// Tab: the next cell in row order.
        case next
        /// Shift-Tab: the previous cell.
        case previous
        /// Return: the cell below.
        case below
        /// Escape: back to the document (a CellSelection is cleared first).
        case exit
        /// ⌘Return (PR11c): back to the document, as Done.
        case done
    }

    /// What the table editor reads before the text view does (PR11c): a
    /// hardware arrow (with Shift, `extend`), Backspace/Delete, typing, and
    /// the clipboard. Returns whether the editor handled it (a CellSelection,
    /// a move across a cell edge, cells to paste); false lets the text view go on.
    enum TableKey: Equatable {
        enum Direction: Equatable {
            case left, right, up, down
        }
        case arrow(Direction, extend: Bool)
        case delete
        case typing
        case copy, cut, paste, pastePlain
    }

    @ObservationIgnored var tableKey: ((TableKey) -> Bool)?

    /// Where `showCell` leaves the caret.
    enum CellCaret {
        /// The cell's text selected (`goToNextCell`); a caret at the end of a
        /// multi-paragraph cell.
        case selectAll
        case start
        case end
    }

    /// Set on a table surface's coordinator: Tab, Shift-Tab, Return and Escape
    /// move between cells instead of nesting or splitting blocks, and
    /// Backspace at a paragraph's start does nothing (BlockNote keeps the
    /// cell). Returns whether the key was handled.
    @ObservationIgnored var tableMove: ((TableMove) -> Bool)?
    /// A column surface (PR12a) or focused source editor (PR14): Escape returns.
    @ObservationIgnored var onExit: (() -> Void)?
    /// Focused source editor (PR14): ⌘Return closes.
    @ObservationIgnored var onDone: (() -> Void)?
    /// The text just became read-only over a composition: the screen leaves Editing with it, so a
    /// tap edits again.
    @ObservationIgnored var onRefusedComposition: (() -> Void)?
    /// Opens the link sheet for `⌘K` / Edit menu link action.
    @ObservationIgnored var onRequestLinkEdit: ((NativeLinkTarget) -> Void)?
    /// When editing a scoped source surface (PR14), identifies `mathBlock`,
    /// `diagram`, or inline `math`.
    @ObservationIgnored var sourceKind: NativeSourceKind?

    /// Shows the cell made of `blockIDs` (a table surface) and selects its
    /// text, as prosemirror-tables' `goToNextCell` does; a cell of several
    /// paragraphs gets a caret at its end. View state only.
    func showCell(_ blockIDs: [String], caret: CellCaret = .selectAll) {
        guard let view, let first = blockIDs.first, let last = blockIDs.last,
            let start = surface.rangeIndex.position(for: first), let end = surface.rangeIndex.position(for: last)
        else { return }
        asOneKeyboardChange {
            surface.setFocus(Set(blockIDs))
            let lower = surface.rangeIndex.entries[start].textRange.location
            let upper = NSMaxRange(surface.rangeIndex.entries[end].textRange)
            let range: NSRange =
                switch caret {
                case .start: NSRange(location: lower, length: 0)
                case .end: NSRange(location: upper, length: 0)
                case .selectAll:
                    start == end
                        ? NSRange(location: lower, length: upper - lower) : NSRange(location: upper, length: 0)
                }
            lastCaret = range.location
            if view.selectedRange != range { selection.place(range) }
        }
        refreshSelectionMarks()
    }

    /// The table editor refused something before posting it (PR11c): its notice.
    func refuse(_ notice: L10nKey) { noticeKey = notice }

    /// A table structure command from the table editor (PR11b): one barrier
    /// on the table block, journaled before it is shown; the caret keeps its
    /// offsets in its paragraph (remapped), and the editor re-reads the grid
    /// when the result shows.
    @discardableResult
    func applyTable(_ tableID: String, _ command: BlockNoteTableCommand) -> Bool {
        guard let view, view.isEditable, !isFrozen, !isDetached, !compositionOwnsView else { return false }
        let selection = view.selectedRange
        let remapping = surface.rangeIndex.entry(atUTF16: selection.location).map {
            (blockID: $0.blockID, offset: max(0, selection.location - $0.textRange.location), length: selection.length)
        }
        return applyStructural(
            tableID, .table(command), refusal: .native_editor_input_unavailable, remapping: remapping)
    }

    /// A column group structure command from the column editor (PR12b): one
    /// barrier on the group, journaled before it is shown; the caret keeps
    /// its offsets in its block. The editor re-reads the group when the
    /// result shows.
    @discardableResult
    func applyColumns(_ groupID: String, _ command: BlockNoteColumnCommand, expecting: [String]? = nil) -> Bool {
        guard let view, view.isEditable, !isFrozen, !isDetached, !compositionOwnsView else { return false }
        let selection = view.selectedRange
        let remapping = surface.rangeIndex.entry(atUTF16: selection.location).map {
            (blockID: $0.blockID, offset: max(0, selection.location - $0.textRange.location), length: selection.length)
        }
        return applyStructural(
            groupID, .columns(command, expecting: expecting), refusal: .native_editor_input_unavailable,
            remapping: remapping)
    }

    /// Shift-Return in a table cell (PR11b): one hard break at the caret
    /// (BlockNote's `setHardBreak`), a barrier like Return in prose.
    @discardableResult
    func insertLineBreak() -> Bool {
        guard tableMove != nil, let view, view.isEditable, !isFrozen, !isDetached, !compositionOwnsView else {
            return false
        }
        let selection = view.selectedRange
        guard selection.length == 0, let entry = surface.rangeIndex.entry(atUTF16: selection.location),
            selection.location <= NSMaxRange(entry.textRange)
        else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        return applyStructural(
            entry.blockID, .lineBreak(offset: selection.location - entry.textRange.location),
            refusal: .native_editor_input_unavailable,
            retry: again { [weak self] in self?.insertLineBreak() ?? false }, readsSelection: true)
    }

    /// Back from a table (PR11a): the caret at the start of the block after
    /// it (the table itself is one atomic character), and the keyboard up.
    func focus(after blockID: String) {
        guard let view, let position = surface.rangeIndex.position(for: blockID) else { return }
        if surface.rangeIndex.entries.indices.contains(position + 1) {
            let caret = NSRange(location: surface.rangeIndex.entries[position + 1].textRange.location, length: 0)
            asOneKeyboardChange { selection.place(caret) }
        }
        _ = view.becomeFirstResponder()
    }

    /// Back from the focused source editor (PR14): places the caret after a
    /// source block card or immediately after an inline `<math>` chip.
    func focus(after request: NativeSourceRequest) {
        switch request {
        case .block(let blockID):
            focus(after: blockID)
        case .inlineMath(let blockID, let utf16Offset):
            focus(at: blockID, offset: utf16Offset + 1)
            _ = view?.becomeFirstResponder()
        }
    }

    /// The caret (or a selection) in `blockID` at `offset` (PR12c: a jump
    /// into a column, a block that moved into this column). The selection
    /// only: nothing is written.
    func focus(at blockID: String, offset: Int = 0, length: Int = 0) {
        guard let entry = surface.rangeIndex.entry(for: blockID) else { return }
        let text = entry.textRange
        let location = text.location + min(max(0, offset), text.length)
        let range = NSRange(location: location, length: max(0, min(length, NSMaxRange(text) - location)))
        asOneKeyboardChange { selection.place(range) }
    }

    /// Back from the link editor while this surface
    /// still types: the caret and the keyboard come back where the sheet found them. Called from
    /// the sheet's own `onDismiss`, never from a SwiftUI update (taking focus there freezes the
    /// app on iPad).
    func restoreFocus() {
        guard canFormat, let view, view.window != nil, !view.isFirstResponder else { return }
        _ = view.becomeFirstResponder()
    }

    /// A block this surface moved or joined away left it (across a column's
    /// edge, PR12c): its id, the selection's offset and length in it, and
    /// the keys held meanwhile, which belong where the block went.
    @ObservationIgnored var onBlockLeft: ((BlockLeft) -> Void)?

    struct BlockLeft {
        var blockID: String
        var offset: Int
        var length: Int
        var keys: [Intent]
    }

    /// The caret's block went elsewhere: its held keys go with it, never
    /// replayed here; any queued drag-drop moves on this surface settle false.
    private func blockLeft(_ blockID: String, offset: Int, length: Int) {
        let previous = intents
        intents = []
        var keys: [Intent] = []
        var droppedMoves: [Intent] = []
        for intent in previous {
            switch intent {
            case .insert, .deleteBackward: keys.append(intent)
            case .moveBlock: droppedMoves.append(intent)
            }
        }
        onBlockLeft?(BlockLeft(blockID: blockID, offset: offset, length: length, keys: keys))
        settleDroppedMoveIntents(droppedMoves)
    }

    /// Keys held by the column a block left, typed here after the caret
    /// followed it (PR12c).
    func adopt(_ keys: [Intent]) {
        for key in keys { hold(key) }
        replayIntents()
    }

    /// Held keys' text, for a recovery entry when no column took them.
    static func text(of keys: [Intent]) -> String {
        keys.reduce(into: "") { text, key in if case .insert(let typed) = key { text += typed } }
    }

    /// A delivered patch that was not this surface's own command: the selection
    /// is restored from the session's endpoints after the delivery.
    @ObservationIgnored private var needsRestore = false

    // MARK: - Deliveries (PR08b)

    /// The one composition rule (PR08b): while marked text owns the view,
    /// whole deliveries wait unapplied, results included; its commit or cancel
    /// applies them in order.
    ///
    /// **Bounded delivery (PR08c).** A surface with
    /// `DocumentReplicaSession.deliveryBound` deliveries waiting (in the
    /// session's stream, or here behind marked text) asks for a resync: what
    /// arrives until its reset keeps only its answers, and the reset shows the
    /// canonical state under a new epoch. Keys typed meanwhile are held.
    func apply(_ delivery: ReplicaDelivery) {
        if case .reset? = delivery.resync {
            resyncsAsked = max(0, resyncsAsked - 1)
            // Everything queued before it is shown by it.
            queued = queued.compactMap { $0.withoutPatches() }
            queued.append(delivery)
        } else if resyncsAsked > 0 {
            if let answers = delivery.withoutPatches() { queued.append(answers) }
        } else {
            queued.append(delivery)
        }
        guard !compositionOwnsView else {
            let sinceReset = queued.count - (queued.lastIndex { $0.resync != nil }.map { $0 + 1 } ?? 0)
            if resyncsAsked == 0, sinceReset >= DocumentReplicaSession.deliveryBound { requestResync() }
            return
        }
        drain()
    }

    /// The session's resync marker (or marked text holding the bound): ask
    /// for the reset. A post that fails froze authoring instead.
    func requestResync() {
        if post(.resync(surfaceID: surfaceID)) { resyncsAsked += 1 }
    }

    /// Every queued patch and result first; then what acts on the display
    /// they reached: a failure that waited, stale retries, held keys. Nothing
    /// is applied while a reset asked for is still on its way.
    private func drain(forceSelectionRefresh: Bool = false) {
        guard resyncsAsked == 0 else { return }
        let deliveries = queued
        queued = []
        var needsSelectionRefresh = forceSelectionRefresh
        for delivery in deliveries {
            if applyNow(delivery) { needsSelectionRefresh = true }
        }
        if failsAfterComposition {
            failsAfterComposition = false
            stopAfterStorageFailure()
            needsSelectionRefresh = true
        }
        if stopsForUnfamiliarContent {
            stopsForUnfamiliarContent = false
            stopForUnfamiliarContent()
            needsSelectionRefresh = true
        }
        let stale = staleAfterDrain
        staleAfterDrain = []
        if !stale.isEmpty {
            needsSelectionRefresh = true
            whileFinishingInputAfterEditing {
                asOneKeyboardChange {
                    for id in stale { handle(.stale(commandID: id), selection: nil) }
                }
            }
        }
        if needsSelectionRefresh { refreshSelectionMarks() }
        if pendingSeed, !isBusy, !compositionOwnsView {
            if view?.isFirstResponder == true || holdsTypedKeys {
                _ = seedEmptyParagraphIfNeeded()
            } else {
                pendingSeed = false
            }
        }
        replayIntents()
    }

    /// Marked text ended: storage is the model's again, and what waited applies.
    private func releaseComposition() {
        surface.holdForComposition(false)
        drain(forceSelectionRefresh: true)
        keepSelectionVisible()
        // Composition hid the drag handle; a cancelled or empty commit changes no selection to bring it back.
        view?.blockDragController?.updateHandle()
    }

    /// Applies one delivery: its patches in order, then its result, as one
    /// keyboard change.
    @discardableResult
    private func applyNow(_ delivery: ReplicaDelivery) -> Bool {
        let becameDetached = delivery.state.detached && !isDetached
        let becameFrozen = delivery.state.frozen && !isFrozen
        let needsRefresh =
            !delivery.events.isEmpty || delivery.result != nil || delivery.resync != nil
            || becameDetached || becameFrozen
        // Only what can move storage or the caret is a keyboard text change:
        // this surface's own keystroke echoes and drain markers are not.
        let changes =
            delivery.events.contains { event in
                guard case .patch(let patch, _) = event else { return true }
                guard let stamp = patch.nativeCommand, stamp.surfaceID == surfaceID else { return true }
                return !surface.predictions.contains { $0.commandID == stamp.commandID }
            }
            || delivery.result.map { result in
                if case .applied(let id, _, _) = result { return barrier?.id == id }
                return true
            } ?? false
        asOneKeyboardChange(if: changes) {
            let wasEmpty = surface.blocks.isEmpty
            needsRestore = false
            surface.resetShownDeltas()
            let shownSelection = blockSelection()
            for event in delivery.events {
                switch event {
                case .patch(let patch, let settled):
                    if patch.nativeCommand?.surfaceID != surfaceID {
                        adjustSlashPageLinkSession(for: patch)
                    }
                    if patch.changes.contains(where: { if case .text = $0 { false } else { true } })
                        || patch.nativeCommand?.surfaceID != surfaceID
                    {
                        structureRevision &+= 1
                    }
                    surface.applyPatch(patch, settled: settled)
                case .compositionDeferred:
                    // The engine's own deferral: the queue already held this delivery.
                    break
                }
            }
            if barrier != nil {
                barrierShown.append(
                    Shown(
                        deltas: surface.shownDeltas, replaced: surface.shownReplaced,
                        retexted: surface.shownRetexted, reset: surface.shownReset))
            }
            canonicalRevision = delivery.revision
            history.mirror(canUndo: delivery.state.canUndo, canRedo: delivery.state.canRedo)
            if case .reset(let epoch)? = delivery.resync {
                self.epoch = epoch
                // Every key posted before the ask was answered before the
                // reset and later ones were held, so normally nothing is
                // pending; anything that is becomes a recovery entry.
                let dropped = surface.rollback()
                for prediction in dropped { composition.finish(prediction.commandID) }
                if let first = dropped.first {
                    composition.recover(dropped.map(\.text).joined(), blockID: first.blockID)
                }
                if let pending = pendingCompositionCommit {
                    pendingCompositionCommit = nil
                    composition.finish(pending.id)
                    composition.recover(pending.text, blockID: pending.blockID)
                }
            }
            if case .stale(let id)? = delivery.result {
                if !pendingInputStarts.isEmpty {
                    pendingInputStarts.removeValue(forKey: id)
                }
                staleAfterDrain.append(id)
            } else if let result = delivery.result {
                let inputStartNs =
                    pendingInputStarts.isEmpty
                    ? nil : result.commandID.flatMap { pendingInputStarts.removeValue(forKey: $0) }
                let shownBefore = (surface.shownDeltas.count, surface.shownReplaced, surface.shownRetexted)
                handle(result, selection: delivery.selection)
                // The rebuild of a cancelled composition's block dropped the session's capture of the
                // selection; a step in flight places its own.
                if case .composition(nil, _) = result, barrier == nil, needsRestore, let shownSelection {
                    follow(shownSelection)
                }
                if case .applied = result, let inputStartNs, NativeEditorDiagnosticsStore.shared.isCollecting {
                    let seq = surface.sessionSeq
                    CATransaction.begin()
                    CATransaction.setCompletionBlock {
                        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- inputStartNs) / 1_000_000.0
                        NativeEditorDiagnosticsStore.shared.recordDuration(
                            .inputToDisplay, durationMs: elapsedMs, sessionSeq: seq)
                    }
                    CATransaction.commit()
                }
                // A rollback or a reconciliation the result caused is shown
                // too: a barrier still in flight maps through it.
                if barrier != nil, surface.shownDeltas.count > shownBefore.0 || surface.shownReplaced != shownBefore.1 {
                    barrierShown.append(
                        Shown(
                            deltas: Array(surface.shownDeltas[shownBefore.0...]),
                            replaced: surface.shownReplaced.subtracting(shownBefore.1),
                            retexted: surface.shownRetexted.subtracting(shownBefore.2), reset: false))
                }
            } else if needsRestore {
                if delivery.selection?.seq == selection.seq {
                    selection.restore(from: delivery.selection)
                } else if let shownSelection {
                    // A newer capture is still in flight: the session's endpoints
                    // are for an older one. Map the view's own range instead.
                    follow(shownSelection)
                }
                // A restore may land in content this patch folded away.
                keepSelectionVisible()
            }
            needsRestore = false
            if wasEmpty, !surface.blocks.isEmpty, delivery.result == nil, barrier == nil, view?.isEditable == true {
                placeCaretInFirstVisibleBlock()
            }
            if delivery.state.detached { isDetached = true }
            if delivery.state.frozen, !isFrozen { stopAfterStorageFailure() }
        }
        if let answer = delivery.availability {
            availability[answer.blockID] = (structureRevision, answer.actions)
            requestedAvailability.remove(answer.blockID)
        }
        if let clipboard = delivery.clipboard, pendingCopies[clipboard.requestID] != nil {
            pendingCopies[clipboard.requestID]?.payload = .some(clipboard.payload)
            flushCopies()
        }
        if let inlineClipboard = delivery.inlineClipboard, pendingCopies[inlineClipboard.requestID] != nil {
            pendingCopies[inlineClipboard.requestID]?.payload = .some(inlineClipboard.payload)
            flushCopies()
        }
        if needsRefresh { refreshSelectionMarks() }
        return needsRefresh
    }

    /// A block-relative point as a document offset, clamped to its block's text.
    private func resolve(_ point: (String, Int)) -> Int? {
        guard let entry = surface.rangeIndex.entry(for: point.0) else { return nil }
        return entry.textRange.location + min(max(0, point.1), entry.textRange.length)
    }

    /// The view's selection as block-relative endpoints.
    private func blockSelection() -> BlockRange? {
        guard let view, view.markedTextRange == nil else { return nil }
        return blockRange(view.selectedRange)
    }

    /// A document range as block-relative endpoints.
    private func blockRange(_ range: NSRange) -> BlockRange? {
        let index = surface.rangeIndex
        guard let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: range.length > 0)
        else { return nil }
        return (
            (index.entries[start.position].blockID, start.offset), (index.entries[end.position].blockID, end.offset)
        )
    }

    /// Moves the view's selection through the text this delivery showed.
    private func follow(_ shown: BlockRange) {
        let delivery = Shown(deltas: surface.shownDeltas, replaced: [], reset: false)
        guard let view, let range = map(shown, through: [delivery][...]) else { return }
        if range != view.selectedRange {
            selection.place(range)
        } else if surface.shownReplaced.contains(shown.start.0) || surface.shownReplaced.contains(shown.end.0) {
            // The session's capture did not survive the rebuild of its block.
            selection.publish(range)
        }
    }

    /// Block-relative endpoints moved through what deliveries showed, as a
    /// document range; nil when an endpoint's block was rebuilt, removed or
    /// reset, or a change overlapped the inside of a range in one block. A
    /// non-empty range keeps a concurrent insertion at either end outside it
    /// (as `NativeSelectionCoordinator.publish` captures it); a caret stays
    /// before one.
    private func map(_ range: BlockRange, through shown: ArraySlice<Shown>) -> NSRange? {
        var start = range.start
        var end = range.end
        let empty = start == end
        for delivery in shown {
            // A block rebuilt with the same text keeps its offsets.
            let rewritten = delivery.replaced.intersection(delivery.retexted)
            guard !delivery.reset, !rewritten.contains(start.0), !rewritten.contains(end.0) else { return nil }
            for applied in delivery.deltas {
                if !empty, start.0 == end.0, applied.blockID == start.0 {
                    guard let moved = TextDelta.rebase(range: start.1..<end.1, assoc: -1, through: applied.deltas)
                    else { return nil }
                    start.1 = moved.lowerBound
                    end.1 = moved.upperBound
                    continue
                }
                if applied.blockID == start.0 {
                    guard
                        let moved = TextDelta.rebase(
                            range: start.1..<start.1, assoc: empty ? -1 : 1, through: applied.deltas)
                    else { return nil }
                    start.1 = moved.lowerBound
                }
                if empty {
                    end = start
                } else if applied.blockID == end.0 {
                    guard let moved = TextDelta.rebase(range: end.1..<end.1, assoc: -1, through: applied.deltas)
                    else { return nil }
                    end.1 = moved.lowerBound
                }
            }
        }
        guard let lower = resolve(start), let upper = resolve(end), upper >= lower else { return nil }
        return NSRange(location: lower, length: upper - lower)
    }

    /// The one rule at every barrier end: a selection the user made while it
    /// was in flight, moved through what was shown since, wins over wherever
    /// the barrier would put the selection, and held keys replay there. A
    /// block the barrier's own echo rebuilt keeps the user's offsets only when
    /// its text is unchanged. Clears the user's selection; true when placed.
    @discardableResult
    private func endBarrierSelection(ownEcho: Bool) -> Bool {
        defer { userSelection = nil }
        guard let user = userSelection else { return false }
        var since = barrierShown[min(user.seen, barrierShown.count)...]
        if ownEcho, let last = since.indices.last {
            since[last].replaced = since[last].replaced.intersection(since[last].retexted)
        }
        guard let range = map(user.anchors, through: since) else { return false }
        show(range)
        return true
    }

    /// Shows a selection and captures it again even when the view's range did
    /// not move: the session's capture may not have survived what was shown.
    private func show(_ range: NSRange) {
        if range != view?.selectedRange { selection.place(range) } else { selection.publish(range) }
    }

    /// `range`, posted with the barrier in flight, in the current display.
    private func mapThroughBarrier(_ range: BlockRange, from seen: Int = 0) -> NSRange? {
        map(range, through: barrierShown[min(seen, barrierShown.count)...])
    }

    private func handle(_ result: ReplicaResult, selection resolved: ReplicaSelection?) {
        switch result {
        case .applied(let id, let caret, let journaled):
            if journaled { didJournal() }
            surface.confirm(id)
            settleCopies(after: id, applied: true)
            if let pending = pendingSlashPageLink, pending.commandID == id {
                pendingSlashPageLink = nil
                slashPageLinkSession = SlashPageLinkSession(blockID: pending.blockID, anchor: pending.anchor)
            }
            guard let barrier, barrier.id == id else { return }
            self.barrier = nil
            let onSettled = barrier.onSettled
            let shortcutCheck = pendingShortcutCheck?.barrierID == id ? pendingShortcutCheck : nil
            if shortcutCheck != nil { pendingShortcutCheck = nil }
            defer { onSettled?(true) }
            endUndoStep()
            noticeKey = nil
            if let requested = barrier.requestedSource {
                requestedSource = requested
            }
            if endBarrierSelection(ownEcho: true) {
                // The user's own selection wins, but the typed character is shown: the
                // check still runs (it bails unless the caret sits after the shortcut).
                if let shortcutCheck { runShortcutCheck(shortcutCheck.kind, in: shortcutCheck.blockID) }
                return
            }
            switch barrier.placement {
            case .caret:
                if let caret, let entry = surface.rangeIndex.entry(for: caret.blockID) {
                    selection.place(
                        NSRange(
                            location: entry.textRange.location + min(caret.offset, entry.textRange.length), length: 0))
                } else if let caret, barrier.movesBlock {
                    // Backspace at a column's first block moved it into the previous column.
                    blockLeft(caret.blockID, offset: caret.offset, length: 0)
                } else if barrier.isSeed, !surface.blocks.isEmpty {
                    placeCaretInFirstVisibleBlock()
                }
            case .keeping(let range):
                selection.place(range)
            case .remapping(let blockID, let offset, let length):
                if let entry = surface.rangeIndex.entry(for: blockID) {
                    let text = entry.textRange
                    let location = text.location + min(max(0, offset), text.length)
                    selection.place(NSRange(location: location, length: min(length, NSMaxRange(text) - location)))
                } else if barrier.movesBlock {
                    blockLeft(blockID, offset: offset, length: length)
                }
            case .at(let location):
                typingCaret = NSRange(location: location, length: 0)
                selection.place(NSRange(location: min(location, surface.storage.length), length: 0))
            case .history:
                guard journaled else {
                    lastOutcome = false
                    return
                }
                // A step whose patch changed nothing on screen still moves the caret.
                selection.restore(from: resolved)
                keepSelectionVisible()
                pendingTypingMarks = nil
            case .none:
                break
            }
            noticeKey = nil
            // The typed character is shown now: convert its shortcut, if the caret
            // is still right after it in the same block.
            if let shortcutCheck { runShortcutCheck(shortcutCheck.kind, in: shortcutCheck.blockID) }
        case .refused(let id, let error):
            settleCopies(after: id, applied: false)
            if pendingSlashPageLink?.commandID == id { pendingSlashPageLink = nil }
            guard let barrier, barrier.id == id else { return }
            self.barrier = nil
            let onSettled = barrier.onSettled
            if pendingShortcutCheck?.barrierID == id { pendingShortcutCheck = nil }
            let keptUserSelection = endBarrierSelection(ownEcho: false)
            endUndoStep()
            if barrier.isSeed {
                if !surface.blocks.isEmpty {
                    if !keptUserSelection { placeCaretInFirstVisibleBlock() }
                    onSettled?(true)
                } else {
                    if dropPendingSeedInput() { noticeKey = .native_editor_input_unavailable }
                    lastOutcome = false
                    onSettled?(false)
                }
                return
            }
            lastOutcome = false
            if error == .payloadTooLarge {
                noticeKey = .native_editor_paste_too_large
            } else if error != .unsupportedNativeInput {
                noticeKey = .native_editor_input_unavailable
            } else if let refusal = barrier.refusal {
                noticeKey = refusal
            }
            onSettled?(false)
        case .stale(let id):
            if pendingSlashPageLink?.commandID == id { pendingSlashPageLink = nil }
            guard let barrier, barrier.id == id else {
                settleCopies(after: id, applied: false)
                return
            }
            self.barrier = nil
            let onSettled = barrier.onSettled
            // A selection the user made meanwhile carries over to the retry.
            let carried = userSelection.flatMap { mapThroughBarrier($0.anchors, from: $0.seen) }
            userSelection = nil
            if barrier.isSeed, !surface.blocks.isEmpty {
                if let carried { show(carried) } else { placeCaretInFirstVisibleBlock() }
                onSettled?(true)
                return
            }
            // Once, against the display that now includes what it missed, and
            // from the selection the action was taken at. When that selection
            // cannot be found any more, nothing is retried.
            let origin = barrier.origin.map { mapThroughBarrier($0) }
            var retried = false
            if origin != .some(nil) {
                if let origin = origin ?? nil, origin != view?.selectedRange { selection.place(origin) }
                retried = barrier.retry?() == true
            }
            // The retry posts a new barrier: the shortcut check follows it.
            var shortcutNow: (blockID: String, kind: PendingShortcutKind)?
            if let pending = pendingShortcutCheck, pending.barrierID == id {
                pendingShortcutCheck =
                    retried
                    ? self.barrier.map { (blockID: pending.blockID, barrierID: $0.id, kind: pending.kind) } : nil
                // A retry that predicted instead of posting shows the typed character now.
                if retried, self.barrier == nil { shortcutNow = (pending.blockID, pending.kind) }
            }
            if let carried {
                // The view shows the user's selection; the retry keeps it as theirs.
                if self.barrier != nil { userSelection = blockRange(carried).map { ($0, 0) } }
                show(carried)
            }
            // After the user's selection is back: a caret they moved away keeps the text literal.
            if let shortcutNow { runShortcutCheck(shortcutNow.kind, in: shortcutNow.blockID) }
            if retried, let next = lastCommandID, next != id {
                // A cut's copy follows its retried delete.
                for (copy, pending) in pendingCopies where pending.after == id { pendingCopies[copy]?.after = next }
            } else if barrier.isSeed, pendingSeed {
                // Retry deferred while busy or resetting: `drain()` posts it once idle and replays held keys.
                return
            } else {
                let droppedInput = barrier.isSeed && dropPendingSeedInput()
                settleCopies(after: id, applied: false)
                lastOutcome = false
                if !barrier.isSeed || droppedInput, self.barrier == nil, noticeKey == nil {
                    noticeKey = .native_editor_input_unavailable
                }
                onSettled?(false)
            }
        case .invalidated(let epoch, let id):
            let dropped = (barrier?.id == id) ? barrier?.onSettled : nil
            if barrier?.id == id { barrier = nil }
            if pendingShortcutCheck?.barrierID == id { pendingShortcutCheck = nil }
            settleCopies(after: id, applied: false)
            if pendingSlashPageLink?.commandID == id { pendingSlashPageLink = nil }
            if let predicted = surface.predictions.first(where: { $0.commandID == id }) {
                barrierOnly.insert(predicted.blockID)
            }
            self.epoch = epoch
            lastOutcome = false
            rollBack()
            dropped?(false)
        case .failed:
            let dropped = barrier?.onSettled
            barrier = nil
            pendingShortcutCheck = nil
            pendingSlashPageLink = nil
            userSelection = nil
            lastOutcome = false
            stopAfterStorageFailure()
            dropped?(false)
        case .composition(let id, let result):
            if let id { composition.finish(id) } else { unansweredCancels -= 1 }
            switch result {
            case .committed:
                didJournal()
                if let id { surface.confirm(id) }
                if let pending = pendingCompositionCommit, pending.id == id {
                    pendingCompositionCommit = nil
                    if resolved != nil {
                        selection.restore(from: resolved)
                    } else if let entry = surface.rangeIndex.entry(for: pending.blockID) {
                        selection.place(NSRange(location: NSMaxRange(entry.textRange), length: 0))
                    }
                    keepSelectionVisible()
                    // A composing keyboard's bare space in a block with inline objects
                    // is shown only now; it converts like a typed one.
                    if pending.text == " " { convertMarkdownShortcutIfNeeded(in: pending.blockID) }
                }
            case .failed:
                if let pending = pendingCompositionCommit, pending.id == id {
                    pendingCompositionCommit = nil
                }
                lastOutcome = false
                stopAfterStorageFailure()
            case .orphaned, .cancelled:
                if let pending = pendingCompositionCommit, id == nil || pending.id == id {
                    pendingCompositionCommit = nil
                    if result == .cancelled {
                        composition.recover(pending.text, blockID: pending.blockID)
                    }
                }
                // An orphaned commit's epoch already ended: its rollback keeps the text.
                break
            }
            endUndoStep()
        }
    }

    /// Every pending prediction and held key is dropped from the display and
    /// kept as one recovery entry the user can insert again.
    private func rollBack() {
        let dropped = surface.rollback()
        // A dropped commit's text becomes the recovery entry below.
        for prediction in dropped { composition.finish(prediction.commandID) }
        var text = dropped.map(\.text).joined()
        let droppedIntents = intents
        for case .insert(let typed) in droppedIntents { text += typed }
        intents = []
        typingCaret = nil
        if let pending = pendingCompositionCommit {
            pendingCompositionCommit = nil
            composition.finish(pending.id)
            composition.recover(pending.text, blockID: pending.blockID)
        }
        // Held keys with no prediction behind them are kept too, at the caret's block.
        if let block = dropped.first?.blockID ?? blockSelection()?.start.0 ?? surface.blocks.first?.id {
            composition.recover(text, blockID: block)
        }
        if let view {
            selection.place(NSRange(location: min(view.selectedRange.location, surface.storage.length), length: 0))
        }
        settleDroppedMoveIntents(droppedIntents)
    }

    /// A step must not be posted: one is in flight, or it would overtake a key held behind a
    /// composition cancel. A stale step's retry goes ahead of the keys typed after it.
    private var hasActiveBarrier: Bool {
        barrier != nil || (unansweredCancels > 0 && !intents.isEmpty && !isRetrying)
    }

    /// Something is in flight that the next key must wait for (a resolved
    /// composition's own delivery included: held keys go after its text).
    private var isBusy: Bool { blocksRetries || unansweredCancels > 0 }

    /// What even a stale step's retry waits for.
    private var blocksRetries: Bool {
        barrier != nil || surface.expectsInvalidation
            || surface.predictions.count >= Self.maxPendingTyping || awaitsReset || pendingCompositionCommit != nil
    }

    /// A key must be held: something is in flight, or keys held before it have not been typed yet.
    /// UIKit can deliver the keyboard's next key re-entrantly while a barrier's result is shown,
    /// before `replayIntents` runs; typed at once it overtook the held keys (` @grace` after a
    /// mention chip became `@egrac`).
    /// Two inputs go first anyway: the held key `replayIntents` itself types (`replayed`, passed down
    /// its own call so a key UIKit delivers meanwhile still queues), and a stale step's retry
    /// (`isRetrying`: any step — a key, paste, undo, Return split, slash item), which takes its
    /// step's place ahead of the keys typed after it.
    private func holdsKeys(replayed: Bool = false) -> Bool {
        isRetrying ? blocksRetries : isBusy || (!intents.isEmpty && !replayed)
    }

    /// True while a command, a held key, a composition result or a reset is in flight.
    var hasInFlightWork: Bool {
        barrier != nil || hasUnansweredPrediction || !intents.isEmpty || !pendingCopies.isEmpty || awaitsReset
            || pendingCompositionCommit != nil || pendingSeed
    }

    /// Typing that has not reached the journal: in-flight work, marked text owning the view,
    /// composition text not yet resolved, or a composing keyboard's direct character.
    var hasUnsettledInput: Bool {
        hasInFlightWork || compositionOwnsView || !composition.pendingRecoveries.isEmpty || directInsertion != nil
    }

    /// A prediction whose answer has not arrived (one queued behind a
    /// composition has: it waits for the user, not the session).
    private var hasUnansweredPrediction: Bool {
        // An invalidation or a failure answers every prediction of its epoch.
        guard
            !queued.contains(where: {
                switch $0.result {
                case .invalidated?, .failed?: true
                default: false
                }
            })
        else { return false }
        let answered = Set(
            queued.compactMap { delivery -> UUID? in
                switch delivery.result {
                case .applied(let id, _, _)?, .refused(let id, _)?, .stale(let id)?, .invalidated(_, let id)?,
                    .failed(let id)?, .composition(let id?, _)?:
                    id
                case .composition(nil, _)?, nil: nil
                }
            })
        return surface.predictions.contains { !answered.contains($0.commandID) }
    }

    /// What was done while the view was editable still applies once Done has made it read-only: the
    /// keys held behind a step, and the retry of a step that comes back out of date. The view is
    /// editable for exactly as long as `body` applies them.
    private func whileFinishingInputAfterEditing(_ body: () -> Void) {
        let reopens =
            finishesInputAfterEditing && view?.isEditable == false && !isFrozen && !isDetached && !compositionOwnsView
        if reopens { view?.isEditable = true }
        defer { if reopens { view?.isEditable = false } }
        body()
    }

    private func replayIntents() {
        // Until the last step from before Done has answered: its retry is input from then too.
        defer { if intents.isEmpty, barrier == nil { finishesInputAfterEditing = false } }
        guard !isBusy, !compositionOwnsView, !intents.isEmpty else { return }
        whileFinishingInputAfterEditing {
            // One keyboard change, told after the loop: a key the keyboard delivers then comes
            // after the held keys, typed or held behind the step one of them took.
            asOneKeyboardChange {
                // Held keys and queued drag moves wait for marked text too: they replay after it resolves.
                while !isBusy, !compositionOwnsView, !intents.isEmpty {
                    switch intents.removeFirst() {
                    case .insert(let text): typeKey(text, replayed: true)
                    case .deleteBackward: deleteKey(replayed: true)
                    case .moveBlock(let id, let destination, let onSettled):
                        if !moveBlock(id, to: destination, onSettled: onSettled) {
                            onSettled?(false)
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    private func hold(_ intent: Intent) -> Bool {
        guard intents.count < Self.maxIntents else {
            noticeKey = .native_editor_input_busy
            return false
        }
        intents.append(intent)
        return true
    }

    /// Held keys that are no longer typed where they were meant: their text is kept as a recovery entry.
    private func recoverKeysHeldAfterEditing() {
        var held = ""
        for intent in intents {
            switch intent {
            case .insert(let typed): held += typed
            // A Backspace takes back the key held before it. One aimed at the page's own text has nothing here.
            case .deleteBackward: if !held.isEmpty { held.removeLast() }
            case .moveBlock: break
            }
        }
        intents = []
        finishesInputAfterEditing = false
        if !held.isEmpty, let block = blockSelection()?.start.0 ?? surface.blocks.first?.id {
            composition.recover(held, blockID: block)
        }
    }

    private func settleDroppedMoveIntents(_ dropped: [Intent]) {
        for case .moveBlock(_, _, let onSettled) in dropped {
            onSettled?(false)
        }
    }

    /// Tests: forget earlier outcomes before an action.
    func resetOutcome() { lastOutcome = nil }

    /// Every message goes through the bounded mailbox; a full one stops
    /// authoring rather than lose input silently.
    private func post(_ message: ReplicaMessage) -> Bool {
        guard !isDetached else { return false }
        let trackedCommandID: UUID?
        if case .command(let cmd) = message, NativeEditorDiagnosticsStore.shared.isCollecting {
            if pendingInputStarts.count >= 128 { pendingInputStarts.removeAll(keepingCapacity: true) }
            pendingInputStarts[cmd.command.id] = DispatchTime.now().uptimeNanoseconds
            trackedCommandID = cmd.command.id
        } else {
            trackedCommandID = nil
        }
        guard replica.mailbox.post(message) else {
            if let trackedCommandID { pendingInputStarts.removeValue(forKey: trackedCommandID) }
            stopAfterStorageFailure()
            return false
        }
        if case .compositionCancel = message { unansweredCancels += 1 }
        return true
    }

    // MARK: - Key input hooks (NativeTextView)

    /// A typed key: held while a barrier is in flight, else ordinary input.
    func typeKey(_ text: String, replayed: Bool = false) {
        // Return during a composition commits it, whatever is in flight.
        if composition.isActive, text == "\n" || text == "\r" {
            insertNewline()
            return
        }
        if holdsKeys(replayed: replayed) {
            hold(.insert(text))
            return
        }
        guard let view else { return }
        if text == "\n" || text == "\r" {
            insertNewline(replayed: replayed)
        } else if text == "\t" {
            insertTab(replayed: replayed)
        } else {
            let caret = view.selectedRange
            let blockID = surface.rangeIndex.entry(atUTF16: caret.location)?.blockID
            let typed = replace(range: caret, with: text, replayed: replayed)
            // A markdown prefix converts as its trailing space is typed, never
            // on paste or a multi-character insertion (those take other paths).
            if typed { shortcutCheckAfterTyping(text, blockID: blockID) }
        }
    }

    private static let inlineMarkShortcutTriggers: Set<String> = ["*", "_", "`", "~"]

    /// A typed space or inline-mark closing delimiter: convert a markdown
    /// shortcut now, or once the barrier the keystroke took settles (a
    /// paragraph with inline objects, a block the session refused predictions
    /// for, or a full prediction queue shows nothing yet).
    private func shortcutCheckAfterTyping(_ text: String, blockID: String?) {
        let kind: PendingShortcutKind
        if text == " " {
            kind = .block
        } else if Self.inlineMarkShortcutTriggers.contains(text) {
            kind = .inlineMark
        } else {
            return
        }
        if let barrier, let blockID {
            pendingShortcutCheck = (blockID: blockID, barrierID: barrier.id, kind: kind)
        } else {
            runShortcutCheck(kind)
        }
    }

    @discardableResult
    private func runShortcutCheck(_ kind: PendingShortcutKind, in blockID: String? = nil) -> Bool {
        switch kind {
        case .block: return convertMarkdownShortcutIfNeeded(in: blockID)
        case .inlineMark: return convertInlineMarkShortcutIfNeeded(in: blockID)
        }
    }

    /// The delete key: held while a barrier is in flight.
    func deleteKey(replayed: Bool = false) {
        if holdsKeys(replayed: replayed) {
            hold(.deleteBackward)
            return
        }
        guard let view else { return }
        var range = view.selectedRange
        if range.length == 0 {
            if cancelEmptySlashPageLinkOnBackspace(caretLocation: range.location) { return }
            // A block start is structural (PR04a): a join or a reset to a
            // paragraph, else a quiet no-op. Every other caret takes the command
            // path, which refuses the document-end boundary's separator with a notice.
            if isBlockStart(range.location) {
                deleteBackwardAtBlockStart()
                return
            }
            guard range.location > 0 else { return }
            range = (surface.storage.string as NSString).rangeOfComposedCharacterSequence(at: range.location - 1)
        }
        replace(range: range, with: "", replayed: replayed)
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // Key input reaches `NativeTextView.insertText`, which never asks the
        // delegate; this covers UIKit paths that do, so Return routes once.
        if Self.isNewline(text), view?.isApplyingMarkedText != true {
            // Return over a selection replaces it with a block break.
            if range.length == 0 || composition.isActive || sourceKind == .inlineMath {
                typeKey("\n")
            } else {
                _ = replace(range: range, with: "\n")
            }
            return false
        }
        if allowsUIKitChange(range, text) { return true }
        _ = replace(range: range, with: text)
        return false
    }

    /// UIKit's own marked-text edits must reach storage: the composition owns
    /// that range and commits it once. A composing keyboard also asks here
    /// before its first keystroke; refusing would turn romaji or pinyin into
    /// committed Latin text, so it proceeds to `setMarkedText` or `insertText`,
    /// both overridden. Every other change takes the command path.
    private func allowsUIKitChange(_ range: NSRange, _ text: String) -> Bool {
        guard let view else { return false }
        if view.isApplyingMarkedText || (composition.isActive && view.markedTextRange != nil) { return true }
        // A key typed while the composition still owns the view is held, never written by UIKit.
        guard !compositionOwnsView, let language = inputLanguage(),
            ["ja", "zh", "yue", "ko"].contains(where: { language.hasPrefix($0) }),
            range == view.selectedRange, text.utf16.count == 1,
            !text.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || $0.value == 0xfffc }),
            // The same single-block shape the command path accepts: UIKit must
            // never write across a separator or into a placeholder.
            let entry = surface.rangeIndex.entry(atUTF16: range.location),
            let position = surface.rangeIndex.position(for: entry.blockID),
            range.location >= entry.textRange.location, NSMaxRange(range) <= NSMaxRange(entry.textRange),
            !AttributedDocumentProjection.isPlaceholder(surface.blocks[position]),
            // UIKit must never write into folded content either (PR06b).
            !surface.isHidden(position: position)
        else { return false }
        directInsertion = (range, text)
        return true
    }

    /// Our overrides never let UIKit write storage outside marked text, except
    /// a composing keyboard's direct character: undo UIKit's write and submit
    /// it as an ordinary durable command. Anything else bypassed the journal:
    /// restore the projection rather than let storage drift from the replica.
    func textViewDidChange(_ textView: UITextView) {
        guard let view, !view.isApplyingMarkedText, !compositionOwnsView else { return }
        let direct = directInsertion
        // Kept until UIKit's own write is undone: the selection changes that
        // causes are not the user's.
        defer { directInsertion = nil }
        if let direct, let blockID = surface.rangeIndex.entry(atUTF16: direct.range.location)?.blockID,
            surface.storage.length == surface.rangeIndex.length + direct.text.utf16.count - direct.range.length,
            (surface.storage.string as NSString).substring(
                with: NSRange(location: direct.range.location, length: direct.text.utf16.count)) == direct.text
        {
            surface.restoreStorage(blockID: blockID)
            if holdsKeys() {
                // Behind a barrier, the keyboard's own character waits like any key.
                selection.place(direct.range)
                hold(.insert(direct.text))
                return
            }
            // A refused command must still leave storage equal to the model.
            let typed = replace(range: direct.range, with: direct.text)
            if !typed, !surface.storageMatchesModel {
                surface.restoreStorage()
            }
            // A composing keyboard's space is a typed space like any other.
            if typed { shortcutCheckAfterTyping(direct.text, blockID: blockID) }
            return
        }
        // A late notification for marked text this view already cleared and
        // reconciled has nothing to undo.
        guard !surface.storageMatchesModel else { return }
        surface.restoreStorage()
        noticeKey = .native_editor_input_unavailable
    }

    /// iOS 26 can supply disjoint ranges. Its fallback passes their union to
    /// the older delegate, which would incorrectly delete intervening text.
    func textView(_ textView: UITextView, shouldChangeTextInRanges ranges: [NSValue], replacementText text: String)
        -> Bool
    {
        if Self.isNewline(text), view?.isApplyingMarkedText != true {
            guard ranges.count == 1, let range = ranges.first?.rangeValue else {
                noticeKey = .native_editor_input_unavailable
                return false
            }
            if range.length == 0 || composition.isActive || sourceKind == .inlineMath {
                typeKey("\n")
            } else {
                _ = replace(range: range, with: "\n")
            }
            return false
        }
        if ranges.count == 1, let range = ranges.first?.rangeValue, allowsUIKitChange(range, text) { return true }
        guard ranges.count == 1, let range = ranges.first?.rangeValue else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        _ = replace(range: range, with: text)
        return false
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        isEditingBlurred = false
        refreshInlinePicker()
        seedEmptyParagraphIfNeeded()
    }

    /// Focus loss normally reaches `unmarkText` first, which commits like
    /// UIKit. A composition still active here was never confirmed: end it
    /// without writing and keep its text as an explicit recovery entry.
    func textViewDidEndEditing(_ textView: UITextView) {
        // An allowance for a keystroke that never arrived ends with editing.
        directInsertion = nil
        // Keys typed while the seed waited still need a paragraph to land in.
        if !holdsTypedKeys { pendingSeed = false }
        isEditingBlurred = true
        slashPageLinkSession = nil
        pendingSlashPageLink = nil
        slashMenuHighlight = nil
        inlinePickerHighlight = nil
        activeInlineTrigger = nil
        guard composition.isActive else { return }
        view?.dropMarkedText()
        composition.interrupt()
        releaseComposition()
    }

    /// UIKit's selection, including hardware Shift-arrows, is published as
    /// directed relative endpoints so it survives peer edits and rebuilds.
    /// Marked text owns storage and its offsets are stale until the
    /// composition reconciles, so publication waits for that.
    func textViewDidChangeSelection(_ textView: UITextView) {
        guard let view, !view.isApplyingMarkedText, !compositionOwnsView else { return }
        if !surface.isApplyingPatch {
            pendingTypingMarks = nil
            revealCaret(in: view)
            // The user moved while a barrier is in flight: that selection, not
            // the barrier's caret, is where held keys go. (Not UIKit moving the
            // caret past a composing keyboard's direct character, nor the
            // editor's own placement.)
            if barrier != nil, directInsertion == nil, !selection.isRestoring {
                userSelection = blockSelection().map { ($0, barrierShown.count) }
            }
            // A selection made after Done is the reader's: keys still held are not typed over it, and the
            // view is not reopened for a step from before, so a text step that comes back out of date is
            // dropped with the input notice.
            if finishesInputAfterEditing, !view.isEditable, !selection.isRestoring { recoverKeysHeldAfterEditing() }
        }
        lastCaret = view.selectedRange.location
        selection.selectionDidChange()
        refreshSelectionMarks()
        view.blockDragController?.updateHandle()
    }

    /// A caret UIKit placed never rests in folded content: it moves past the
    /// folded run when it moved forward, else (or with no previous caret) back
    /// to the end of the visible block before it, the toggle's title.
    private func revealCaret(in view: NativeTextView) {
        let range = view.selectedRange
        guard range.length == 0, surface.isHidden(atUTF16: range.location) else { return }
        let forward = lastCaret.map { range.location > $0 } ?? false
        view.selectedRange = NSRange(location: visibleLocation(range.location, forward: forward), length: 0)
    }

    /// After a fold or a restored selection: a start inside folded content
    /// moves forward to the end of its hidden run, an end moves back to the
    /// run's start, and a caret (or a selection within one run) collapses to
    /// the end of the toggle's title. The engine's selection follows.
    ///
    /// A selection is trimmed to visible content, never grown over the fold:
    /// a start in a folded run moves forward to its end, an end backward to
    /// its start, and both in one run (or a caret) collapse to the title's
    /// end. A selection with no endpoint in folded content is left alone, so
    /// this never fights a drag over visible text.
    private func keepSelectionVisible() {
        guard let view, !compositionOwnsView else { return }
        let range = view.selectedRange
        let start = hiddenRun(at: range.location)
        let end = range.length > 0 ? hiddenRun(at: NSMaxRange(range)) : start
        guard start != nil || end != nil else { return }
        let visible: NSRange
        if let run = start ?? end, range.length == 0 || start == end {
            visible = NSRange(location: max(0, run.location - 1), length: 0)
        } else {
            let lower = start.map(NSMaxRange) ?? range.location
            let upper = end?.location ?? NSMaxRange(range)
            visible = NSRange(location: lower, length: max(0, upper - lower))
        }
        guard visible != range else { return }
        lastCaret = visible.location
        selection.place(visible)
    }

    /// The folded run holding `location`, if it is hidden.
    private func hiddenRun(at location: Int) -> NSRange? {
        guard surface.isHidden(atUTF16: location) else { return nil }
        return surface.hiddenRanges.first { NSLocationInRange(location, $0) }
    }

    /// `location` itself when it is shown; otherwise the start of the first
    /// visible block after its folded run (`forward`, when there is one) or the
    /// text end of the visible block before it.
    private func visibleLocation(_ location: Int, forward: Bool) -> Int {
        guard surface.isHidden(atUTF16: location),
            let run = surface.hiddenRanges.first(where: { NSLocationInRange(location, $0) })
        else { return location }
        if forward, NSMaxRange(run) < surface.storage.length { return NSMaxRange(run) }
        return max(0, run.location - 1)
    }

    /// `marks`, when given, is the complete mark set the text carries (a link
    /// edit); otherwise typing takes the marks at the caret. `replayed`: see `holdsKeys`.
    @discardableResult
    func replace(
        range: NSRange, with text: String, marks: [TextMark]? = nil, holdWhenBusy: Bool = true, replayed: Bool = false
    ) -> Bool {
        directInsertion = nil
        guard let view, view.isEditable, !isFrozen, !isDetached else { return false }
        guard range.length != 0 || !text.isEmpty else { return false }
        // The composition owns input until it reconciles: UIKit's offsets are
        // stale and a second command would race the commit.
        guard view.markedTextRange == nil, !composition.isActive else { return false }
        // The software keyboard also types through the delegate and UITextInput
        // `replace`, not only `insertText`: behind a barrier, typing at the caret
        // and deleting the character before it are held like keys.
        // Typing over a selection is held the same way and replays over the
        // selection then current.
        if holdsKeys(replayed: replayed), holdWhenBusy {
            if range == view.selectedRange, !text.isEmpty {
                hold(.insert(text))
                return true
            }
            let caret = view.selectedRange
            if text.isEmpty, range.length > 0,
                range == caret
                    || (caret.length == 0 && NSMaxRange(range) == caret.location
                        && range
                            == (surface.storage.string as NSString).rangeOfComposedCharacterSequence(
                                at: range.location))
            {
                hold(.deleteBackward)
                return true
            }
            noticeKey = .native_editor_input_busy
            return false
        }
        // Anything else would read offsets a commit still in flight owns.
        guard !compositionOwnsView else { return false }
        // Backspace on an empty slash-initiated page search cancels the session
        // without deleting the preceding character or joining blocks.
        if text.isEmpty, range.length == 1, view.selectedRange == NSRange(location: NSMaxRange(range), length: 0),
            cancelEmptySlashPageLinkOnBackspace(caretLocation: NSMaxRange(range))
        {
            return false
        }
        // The software keyboard deletes the separator before a block start
        // through the delegate or UITextInput `replace`, not `deleteBackward`:
        // it is the same boundary Backspace.
        if text.isEmpty, range.length == 1, view.selectedRange == NSRange(location: NSMaxRange(range), length: 0),
            isBlockStart(NSMaxRange(range))
        {
            return deleteBackwardAtBlockStart()
        }
        // Subtraction, rather than NSMaxRange, also rejects overflowing ranges.
        guard range.location >= 0, range.length >= 0, range.location <= surface.storage.length,
            range.length <= surface.storage.length - range.location,
            !text.unicodeScalars.contains(where: { $0.value == 0xfffc })
        else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        let text = NativeClipboard.normalizingLineBreaks(text)
        if sourceKind == .inlineMath, text.contains("\n") {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        // In a scoped source surface, Select All (0..<storage.length) and carets
        // at or after the synthetic trailing newline separator clamp into the source text.
        var range = range
        if let clamped = clampedSourceRange(range) {
            range = clamped
            if range.length == 0, text.isEmpty {
                selection.place(NSRange(location: range.location, length: 0))
                return true
            }
        }
        // Within one block's text and without a line break: ordinary typing.
        // A code block keeps its line breaks as source. Anything else (a
        // selection across blocks, pasted or dictated lines) is one range command.
        guard let entry = surface.rangeIndex.entry(atUTF16: range.location),
            range.location <= NSMaxRange(entry.textRange),
            range.length <= NSMaxRange(entry.textRange) - range.location,
            !text.contains("\n") || isCode(entry.blockID)
        else { return replaceRange(range, with: text) }
        guard let position = surface.rangeIndex.position(for: entry.blockID),
            !AttributedDocumentProjection.isPlaceholder(surface.blocks[position]), !surface.isHidden(position: position)
        else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        let offset = range.location - entry.textRange.location
        let blockRange = offset..<(offset + range.length)
        let runs = surface.blocks[position].runs
        let typed = text.isEmpty ? nil : typingMarks(marks, runs: runs, blockRange)
        let caret = NSRange(location: range.location + text.utf16.count, length: 0)
        // Typing continues one undo step only from where typing left the caret.
        let undoBefore = view.selectedRange != typingCaret
        guard barrier == nil, !holdWhenBusy || !awaitsReset else { return false }
        guard holdWhenBusy || (pendingCompositionCommit == nil && !awaitsReset),
            canPredict(surface.blocks[position], blockRange, text, typed)
        else {
            // The engine's own validation decides: shown on its result.
            let retryMarks = marks ?? pendingTypingMarks
            let posted = postBarrier(
                entry.blockID, .replace(range: blockRange, replacement: text, marks: typed),
                refusal: .native_editor_input_unavailable, placement: .at(caret.location), undoBefore: undoBefore,
                undoAfter: false,
                retry: again(at: range) { [weak self] in
                    self?.replace(range: $0, with: text, marks: retryMarks, holdWhenBusy: holdWhenBusy) ?? false
                })
            if posted { pendingTypingMarks = nil }
            return posted
        }
        let command = NativeEditCommand(
            id: UUID(), baseRevision: canonicalRevision, blockID: entry.blockID, range: blockRange,
            replacement: text, marks: typed)
        guard
            post(
                .command(
                    ReplicaCommand(
                        surfaceID: surfaceID, epoch: epoch, predicted: true, command: command,
                        undoBefore: undoBefore, undoAfter: false)))
        else { return false }
        lastCommandID = command.id
        asOneKeyboardChange {
            surface.predict(
                NativeTextSurface.Prediction(
                    commandID: command.id, blockID: entry.blockID, range: blockRange, text: text,
                    marks: typed ?? NativeMarkSelection.inherited(runs, at: blockRange.lowerBound)))
            pendingTypingMarks = nil
            typingCaret = caret
            selection.place(caret)
        }
        noticeKey = nil
        return true
    }

    /// Option A's prediction guard: the checks `DocumentEngine.replaceText`
    /// makes that the display can make (a writable, projectable text without a
    /// placeholder, no line break outside code, no object character, no split
    /// surrogate). The session refuses anything else, and a block it refused
    /// once is typed through barriers from then on.
    private func canPredict(_ block: BlockSnapshot, _ range: Range<Int>, _ text: String, _ marks: [TextMark]?) -> Bool {
        guard !surface.expectsInvalidation, unansweredCancels == 0, !barrierOnly.contains(block.id), !block.isOpaque,
            !block.hasInlineObjects,
            !AttributedDocumentProjection.isPlaceholder(block), BlockNoteWriter.nativePropSchemas[block.node] != nil,
            // A table cell's hard break (PR11a): shown, not typed into.
            block.node == "codeBlock" || !block.runs.contains(where: { $0.text.contains("\n") }),
            surface.predictions.count < Self.maxPendingTyping,
            !text.unicodeScalars.contains(where: {
                $0.value == 0xfffc || (CharacterSet.newlines.contains($0) && !(block.node == "codeBlock" && $0 == "\n"))
            }),
            marks?.allSatisfy({ $0.valueJSON != "null" }) != false
        else { return false }
        if let sourceKind {
            guard SourceBlock.isValidReplacement(text, node: sourceKind.nodeName),
                marks?.isEmpty != false
            else { return false }
        }
        let units = Array(block.runs.map(\.text).joined().utf16)
        if let sourceKind {
            let maxUTF16 = sourceKind.maxUTF16
            guard text.utf16.count <= maxUTF16,
                units.count - range.count <= maxUTF16 - text.utf16.count
            else { return false }
        }
        func boundary(_ offset: Int) -> Bool {
            guard offset >= 0, offset <= units.count else { return false }
            return offset == 0 || offset == units.count
                || !(0xd800...0xdbff).contains(units[offset - 1]) || !(0xdc00...0xdfff).contains(units[offset])
        }
        return boundary(range.lowerBound) && boundary(range.upperBound)
    }

    /// One range command replacing a document range that may span blocks.
    /// The end-of-document boundary ends a range (the last block's text end)
    /// but is never a caret. Every block it touches must be typeable: anything
    /// else is refused with a notice before any write.
    private func replaceRange(_ range: NSRange, with text: String) -> Bool {
        let index = surface.rangeIndex
        guard let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: range.length > 0),
            start != end || !text.isEmpty
        else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        guard !touchesFoldedContent(start.position, end.position) else {
            noticeKey = .native_editor_range_unavailable
            return false
        }
        let lines = NativeRangeCommand.lines(of: text)
        let command = NativeRangeCommand(
            startOffset: start.offset, endBlockID: index.entries[end.position].blockID, endOffset: end.offset,
            replacement: text, newBlockIDs: (1..<lines.count).map { _ in UUID().uuidString })
        return applyStructural(
            index.entries[start.position].blockID, .range(command), refusal: .native_editor_range_unavailable,
            retry: again(at: range) { [weak self] in self?.replaceRange($0, with: text) ?? false })
    }

    /// Return: one durable structural command at the caret, or a range
    /// replacement over a selection. While text is marked, Return commits the
    /// composition (PR03) and never splits it.
    @discardableResult
    func insertNewline(replayed: Bool = false) -> Bool {
        directInsertion = nil
        guard let view, view.isEditable, !isFrozen, !isDetached else { return false }
        if composition.isActive {
            view.dropMarkedText()
            return commitComposition()
        }
        if !compositionOwnsView, commitHighlightedInlinePicker() { return true }
        // In a table, Return moves to the cell below (no-op on the last row).
        if let tableMove, !compositionOwnsView { return tableMove(.below) || true }
        // A commit still in flight owns the view: Return waits like any key.
        if compositionOwnsView {
            hold(.insert("\n"))
            return true
        }
        // Inline math (PR14): Return exits back to the document/cell after the chip.
        if sourceKind == .inlineMath {
            onExit?()
            return true
        }
        let selection = view.selectedRange
        if selection.length > 0, view.markedTextRange == nil {
            return replace(range: selection, with: "\n", replayed: replayed)
        }
        let effectiveSelection = clampedSourceRange(selection) ?? selection
        guard view.markedTextRange == nil, effectiveSelection.length == 0,
            let entry = surface.rangeIndex.entry(atUTF16: effectiveSelection.location),
            let position = surface.rangeIndex.position(for: entry.blockID),
            effectiveSelection.location <= NSMaxRange(entry.textRange),
            !AttributedDocumentProjection.isPlaceholder(surface.blocks[position])
        else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        // BlockNote's Enter in a code block inserts a line break in the block.
        if isCode(entry.blockID) { return replace(range: effectiveSelection, with: "\n", replayed: replayed) }
        let block = surface.blocks[position]
        // Plain `---`, `***`, `___` + Return converts the paragraph into a
        // divider; a ``` fence (with an optional language) becomes a code block.
        // A paragraph with inline objects is never a fence: its text carries
        // their placeholders, which no language accepts. Only Return at the
        // end converts; with the caret inside the text it splits there.
        if block.node == "paragraph", tableMove == nil, sourceKind == nil, !block.hasInlineObjects,
            effectiveSelection.length == 0,
            effectiveSelection.location == entry.textRange.location + text(of: block).utf16.count,
            let match = detectEnterShortcut(text: text(of: block))
        {
            let length = text(of: block).utf16.count
            switch match.kind {
            case .divider:
                let ids = [UUID().uuidString, UUID().uuidString]
                return applyStructural(
                    entry.blockID, .insertDivider(ids: ids, removing: 0..<length),
                    refusal: .native_editor_input_unavailable,
                    retry: again { [weak self] in self?.insertNewline() ?? false },
                    readsSelection: true)
            case .codeBlock(let language):
                // A language the engine's `language` prop refuses would turn
                // Return into a refusal; such a fence splits as ordinary text.
                guard language.isEmpty || isValidCodeBlockLanguage(language) else { break }
                let props = language.isEmpty ? [] : [ProjectedProp(key: "language", value: .string(language))]
                return applyStructural(
                    entry.blockID, .blockType(node: "codeBlock", props: props, removing: 0..<length),
                    refusal: .native_editor_input_unavailable,
                    retry: again { [weak self] in self?.insertNewline() ?? false },
                    readsSelection: true)
            default:
                break
            }
        }
        let offset = effectiveSelection.location - entry.textRange.location
        // BlockNote's Enter reads whether the toggle (or a toggle parent) is open.
        let open = Set([entry.blockID, surface.blocks[position].parentID].compactMap { $0 }.filter(surface.isExpanded))
        return applyStructural(
            entry.blockID, .split(offset: offset, newID: UUID().uuidString, open: open),
            refusal: .native_editor_input_unavailable, retry: again { [weak self] in self?.insertNewline() ?? false },
            readsSelection: true)
    }

    /// A markdown typing shortcut: a paragraph whose text now starts with a
    /// prefix and whose caret sits right after it becomes that block type, the
    /// prefix removed in the same transaction (BlockNote's input rule). Only a
    /// plain paragraph converts; a locked, opaque, table-cell or scoped-source
    /// block stays literal, and so does a prefix typed mid-line.
    @discardableResult
    private func convertMarkdownShortcutIfNeeded(in blockID: String? = nil) -> Bool {
        // A prediction count at the cap is not a reason to skip: the structural
        // command has its own busy handling, like the slash menu's choice.
        guard barrier == nil, !surface.expectsInvalidation, !awaitsReset, pendingCompositionCommit == nil,
            !compositionOwnsView, sourceKind == nil, tableMove == nil,
            let view, view.isEditable, !isFrozen, !isDetached, view.selectedRange.length == 0,
            let entry = surface.rangeIndex.entry(atUTF16: view.selectedRange.location),
            let position = surface.rangeIndex.position(for: entry.blockID)
        else { return false }
        let block = surface.blocks[position]
        guard block.node == "paragraph", !block.isOpaque, !block.isLocked,
            !AttributedDocumentProjection.isPlaceholder(block), !surface.isHidden(position: position),
            blockID == nil || entry.blockID == blockID
        else { return false }
        let text = text(of: block)
        let caret = view.selectedRange.location - entry.textRange.location
        guard caret > 0, caret <= text.utf16.count, let match = detectMarkdownShortcut(text: text) else {
            return false
        }
        // The caret must be right after the prefix: a prefix typed mid-line, or
        // one the caret has moved away from, stays literal.
        let consumed = text.utf16.count - match.remainderText.utf16.count
        guard caret == consumed else { return false }
        // The native editor offers headings 1–3 only; "#### " and deeper stay literal.
        if case .heading(let level) = match.kind, level > 3 { return false }
        guard var type = Self.slashType(.convert(match.kind)) else { return false }
        if case .checklistItem(let checked) = match.kind {
            type.props.append(ProjectedProp(key: "checked", value: .bool(checked)))
        }
        // "3. " starts the list at 3, as BlockNote's input rule does; "1. " writes no start.
        if let start = match.listStart {
            type.props.append(ProjectedProp(key: "start", value: .int(start)))
        }
        return applyStructural(
            entry.blockID, .blockType(node: type.node, props: type.props, removing: 0..<consumed),
            refusal: .native_editor_input_unavailable,
            retry: again { [weak self] in self?.convertMarkdownShortcutIfNeeded() ?? false },
            readsSelection: true)
    }

    /// An inline markdown mark shortcut (`**x**`, `__x__`, `*x*`, `_x_`,
    /// `` `x` ``, `~~x~~`): deletes the delimiters and applies the mark to the
    /// body in one transaction, placing the caret right after the formatted
    /// text with the new mark cleared for subsequent typing. Works in prose
    /// blocks and table cells; never in code blocks, code-marked text, opaque
    /// cards or scoped source editors.
    @discardableResult
    private func convertInlineMarkShortcutIfNeeded(in blockID: String? = nil) -> Bool {
        guard barrier == nil, !surface.expectsInvalidation, !awaitsReset, pendingCompositionCommit == nil,
            !compositionOwnsView, sourceKind == nil,
            let view, view.isEditable, !isFrozen, !isDetached, view.selectedRange.length == 0,
            let entry = surface.rangeIndex.entry(atUTF16: view.selectedRange.location),
            let position = surface.rangeIndex.position(for: entry.blockID)
        else { return false }
        let block = surface.blocks[position]
        guard block.node != "codeBlock", !block.isOpaque,
            !AttributedDocumentProjection.isPlaceholder(block), !surface.isHidden(position: position),
            blockID == nil || entry.blockID == blockID
        else { return false }
        let blockText = text(of: block)
        let caret = view.selectedRange.location - entry.textRange.location
        guard caret > 0, caret <= blockText.utf16.count,
            let match = detectInlineMarkShortcut(text: blockText, caretOffset: caret)
        else { return false }
        let spans = NativeMarkSelection.spans(block.runs)
        // Never convert when any part of the shortcut, delimiters included, is already code-marked.
        guard !spans.contains(where: { $0.range.overlaps(match.fullRange) && $0.marks.contains { $0.key == "code" } })
        else { return false }
        var attributes = [TextMark(key: match.markKey, valueJSON: "{}")]
        if match.markKey == "code" {
            // TipTap's code mark excludes every other mark.
            let excluded = Set(
                spans.filter { $0.range.overlaps(match.bodyRange) }
                    .flatMap { $0.marks.map(\.key) }
                    .filter { $0 != "code" }
            ).sorted()
            attributes += excluded.map { TextMark(key: $0, valueJSON: "null") }
        }
        let command = NativeMarkShortcutCommand(match: match, attributes: attributes)
        let targetBlockID = entry.blockID
        let expectedCaretOffset = match.fullRange.lowerBound + match.bodyRange.count
        let addedMarkKey = match.markKey
        return applyStructural(
            targetBlockID, .markShortcut(command),
            refusal: .native_editor_input_unavailable,
            retry: again { [weak self] in self?.convertInlineMarkShortcutIfNeeded() ?? false },
            readsSelection: true,
            onSettled: { [weak self] applied in
                guard applied, let self, let view = self.view, view.selectedRange.length == 0,
                    let pos = self.surface.rangeIndex.textPosition(atUTF16: view.selectedRange.location),
                    self.surface.rangeIndex.entries[pos.position].blockID == targetBlockID,
                    pos.offset == expectedCaretOffset
                else { return }
                let marks = NativeMarkSelection.typing(self.surface.blocks[pos.position].runs, at: pos.offset)
                    .filter { $0.key != addedMarkKey }
                self.pendingTypingMarks = marks
                self.refreshSelectionMarks()
            })
    }

    /// The folded-content rule (PR06b): a range or mark command that touches
    /// any block inside a collapsed toggle is refused before it is armed, so
    /// hidden content is never edited by a visible selection.
    private func touchesFoldedContent(_ first: Int, _ last: Int) -> Bool {
        first <= last && (first...last).contains { surface.isHidden(position: $0) }
    }

    private func isCode(_ blockID: String) -> Bool {
        surface.rangeIndex.position(for: blockID).map { surface.blocks[$0].node == "codeBlock" } == true
    }

    /// Backspace at a block's start: the engine joins a paragraph into the
    /// block above, or resets a heading or list item to a paragraph. The first
    /// paragraph and a block above that is opaque, a placeholder or not
    /// writable text stay a quiet no-op.
    @discardableResult
    func deleteBackwardAtBlockStart() -> Bool {
        directInsertion = nil
        // BlockNote keeps a cell's paragraphs and scoped source surfaces: Backspace at a start does nothing.
        if tableMove != nil || sourceKind != nil { return true }
        guard let view, view.isEditable, !isFrozen, !isDetached,
            !compositionOwnsView, view.selectedRange.length == 0,
            isBlockStart(view.selectedRange.location),
            let entry = surface.rangeIndex.entry(atUTF16: view.selectedRange.location),
            let position = surface.rangeIndex.position(for: entry.blockID)
        else { return false }
        // A paragraph merges into the block above it in preorder; when that is
        // a folded toggle's hidden last descendant, the toggle unfolds first,
        // so the merge never edits hidden content.
        if surface.blocks[position].node == "paragraph", position > 0, surface.isHidden(position: position - 1) {
            surface.reveal(surface.blocks[position - 1].id)
        }
        return applyStructural(
            entry.blockID, .join, refusal: nil,
            retry: again { [weak self] in self?.deleteBackwardAtBlockStart() ?? false }, readsSelection: true)
    }

    /// Tab and Shift-Tab, and the bar's Indent/Outdent (BlockNote's
    /// `nestBlock`/`unnestBlock`): one durable tree move of the caret's block,
    /// with its children. A move changes no text, so the selection stays where
    /// it was. Where BlockNote does nothing (a list's first block, a root block,
    /// the depth bound, a selection across blocks) it is a quiet no-op.
    @discardableResult
    func indent() -> Bool { moveBlock(.indent) }

    @discardableResult
    func outdent() -> Bool {
        if let tableMove { return compositionOwnsView ? false : tableMove(.previous) || true }
        return moveBlock(.outdent)
    }

    /// In a scoped source surface, Select All (`0..<storage.length`) or a caret
    /// at/after the synthetic trailing newline separator (`storage.length`) is
    /// clamped into the source text range.
    private func clampedSourceRange(_ range: NSRange) -> NSRange? {
        guard sourceKind != nil, let entry = surface.rangeIndex.entries.first else { return nil }
        let maxEnd = NSMaxRange(entry.textRange)
        let location = min(range.location, maxEnd)
        let end = min(NSMaxRange(range), maxEnd)
        return NSRange(location: location, length: end - location)
    }

    /// Hardware Tab: two spaces in a code block (BlockNote's
    /// `indentLineWithTab`), the next cell in a table, else `indent()`.
    @discardableResult
    func insertTab(replayed: Bool = false) -> Bool {
        if let tableMove { return compositionOwnsView ? false : tableMove(.next) || true }
        guard sourceKind != .inlineMath else { return false }
        guard let view else { return false }
        let effectiveSelection = clampedSourceRange(view.selectedRange) ?? view.selectedRange
        guard let entry = surface.rangeIndex.entry(atUTF16: effectiveSelection.location) else { return false }
        return isCode(entry.blockID) ? replace(range: effectiveSelection, with: "  ", replayed: replayed) : indent()
    }

    /// Moves `id` and its nested subtree to `destination` as one durable,
    /// undoable command. Selection inside `id` keeps its offsets; otherwise the
    /// caret follows `id` to its new position. Unavailable moves are quiet
    /// no-ops, matching `moveUp`/`moveDown`. `onSettled` runs once the engine
    /// result arrives (`true` when applied, `false` when refused or dropped).
    @discardableResult
    func moveBlock(
        _ id: String, to destination: NativeMoveDestination, onSettled: ((Bool) -> Void)? = nil
    ) -> Bool {
        directInsertion = nil
        guard sourceKind == nil, let view, view.isEditable, !isFrozen, !isDetached, !compositionOwnsView else {
            return false
        }
        // While another barrier or busy work is in flight, queue the drop in
        // FIFO order so it runs once input settles and re-validates against the
        // settled surface then rather than silently dropping the move.
        if !isRetrying, isBusy {
            return hold(.moveBlock(id: id, destination: destination, onSettled: onSettled))
        }
        guard let entry = surface.rangeIndex.entry(for: id), !surface.isHidden(blockID: id) else { return false }
        let targetID = destination.referenceBlockID
        guard surface.rangeIndex.entry(for: targetID) != nil, !surface.isHidden(blockID: targetID) else {
            return false
        }
        if case .firstChild(let parentID) = destination,
            let parent = block(parentID),
            AttributedDocumentProjection.isToggle(parent),
            !surface.isExpanded(parentID)
        {
            return false
        }
        let range = view.selectedRange
        let inBlock =
            range.location >= entry.range.location
            && (range.location < NSMaxRange(entry.range)
                || (range.length == 0 && range.location == surface.rangeIndex.length
                    && entry.blockID == surface.rangeIndex.entries.last?.blockID))
            && NSMaxRange(range) <= NSMaxRange(entry.range)
        let remapping: (blockID: String, offset: Int, length: Int)? =
            inBlock ? (id, range.location - entry.textRange.location, range.length) : nil
        return applyStructural(
            id, .moveBlock(destination), refusal: nil, remapping: remapping,
            retry: again { [weak self] in self?.moveBlock(id, to: destination, onSettled: onSettled) ?? false },
            readsSelection: false, onSettled: onSettled)
    }

    private func moveBlock(_ kind: NativeEditCommand.Kind) -> Bool {
        directInsertion = nil
        guard sourceKind == nil, let view, view.isEditable, !isFrozen, !isDetached, !compositionOwnsView else {
            return false
        }
        let selection = view.selectedRange
        guard let entry = surface.rangeIndex.entry(atUTF16: selection.location),
            selection.location <= NSMaxRange(entry.textRange),
            NSMaxRange(selection) <= NSMaxRange(entry.textRange)
        else { return false }
        return applyStructural(
            entry.blockID, kind, refusal: nil, keeping: selection,
            retry: again { [weak self] in self?.moveBlock(kind) ?? false }, readsSelection: true)
    }

    /// The keyboard (`inputDelegate`) holds an autocorrection or inline
    /// prediction for the text it last saw, and UIKit accepts it, at that
    /// now stale range, when the caret moves outside a text change
    /// (`prepareForSelectionChange`). So a command's storage edit and caret,
    /// or a patch's restored selection, reach it as one text change; nested
    /// calls (a patch inside a command) report once.
    private var keyboardChangeDepth = 0

    private func asOneKeyboardChange<T>(if reported: Bool = true, _ body: () throws -> T) rethrows -> T {
        guard reported else { return try body() }
        keyboardChangeDepth += 1
        if keyboardChangeDepth == 1 { view?.inputDelegate?.textWillChange(view) }
        defer {
            keyboardChangeDepth -= 1
            if keyboardChangeDepth == 0 { view?.inputDelegate?.textDidChange(view) }
        }
        return try body()
    }

    /// `refusal` is the notice for an unsupported shape; nil keeps it quiet.
    /// `keeping` is a selection to restore instead of the command's caret;
    /// `remapping` one to restore at the same offsets in a block that moved.
    /// A barrier: shown when the session's result arrives.
    private func applyStructural(
        _ blockID: String, _ kind: NativeEditCommand.Kind, refusal: L10nKey?, keeping: NSRange? = nil,
        remapping: (blockID: String, offset: Int, length: Int)? = nil, retry: (() -> Bool)? = nil,
        readsSelection: Bool = false, requestedSource: NativeSourceRequest? = nil,
        placement: Barrier.Placement? = nil, onSettled: ((Bool) -> Void)? = nil
    ) -> Bool {
        // Folded content is never the target of a command.
        guard !surface.isHidden(blockID: blockID) else {
            if let refusal { noticeKey = refusal }
            return false
        }
        let resolvedPlacement: Barrier.Placement =
            if let placement {
                placement
            } else if let keeping {
                .keeping(keeping)
            } else if let remapping {
                .remapping(blockID: remapping.blockID, offset: remapping.offset, length: remapping.length)
            } else { .caret }
        // A structural command is its own undo step.
        return postBarrier(
            blockID, kind, refusal: refusal, placement: resolvedPlacement, undoBefore: true, undoAfter: true,
            retry: retry, readsSelection: readsSelection, requestedSource: requestedSource, onSettled: onSettled)
    }

    /// Inserts 1..N empty media blocks at `blockID`'s enclosing depth-0 block
    /// without opening `requestedMedia`. Invokes `onApplied` with the resulting
    /// block IDs in order on `.applied`, or `[]` if the command does not commit.
    @discardableResult
    func insertMediaBatch(
        nodes: [String], at blockID: String, placement: MediaInsertPlacement,
        onApplied: (([String]) -> Void)? = nil
    ) -> Bool {
        guard canFormat, !nodes.isEmpty, surface.rangeIndex.entry(for: blockID) != nil else { return false }
        let ids = nodes.map { _ in UUID().uuidString }
        let paragraphID = UUID().uuidString
        return applyStructural(
            blockID,
            .insertMediaBatch(nodes: nodes, placement: placement, ids: ids, paragraphID: paragraphID),
            refusal: .native_editor_input_unavailable,
            retry: again { [weak self] in
                self?.insertMediaBatch(nodes: nodes, at: blockID, placement: placement, onApplied: onApplied) ?? false
            },
            onSettled: { [weak self] applied in
                guard applied, let self else {
                    onApplied?([])
                    return
                }
                let inserted =
                    self.surface.rangeIndex.entry(for: ids[0]) != nil
                    ? ids
                    : [blockID] + Array(ids.dropFirst())
                onApplied?(inserted)
            })
    }

    /// The formatting bar's Photos & videos pick: one media block per item, in
    /// pick order, each uploading through `mediaUploads` (a photo's bytes, or a
    /// video copied out of the picker's temporary file). An empty pick inserts
    /// nothing.
    @discardableResult
    func insertPickedMedia(_ items: [(node: String, source: NativeMediaUploads.Source)]) -> Bool {
        guard tableMove == nil, tableKey == nil, !items.isEmpty else { return false }
        guard items.count <= NativeMediaDropPaste.maxItemsPerOperation else {
            noticeKey = .native_editor_media_drop_limit
            return false
        }
        guard mediaUploads?.canStartAnyUpload == true else {
            noticeKey = .native_editor_media_upload_offline
            return false
        }
        guard !isBusy else {
            noticeKey = .native_editor_input_busy
            return false
        }
        guard canFormat, let target = mediaInsertionTarget(), let session, let mediaUploads else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        return insertMediaBatch(nodes: items.map(\.node), at: target.blockID, placement: target.placement) {
            [weak session, weak mediaUploads] insertedIDs in
            guard !insertedIDs.isEmpty, let session, !session.isClosed, let mediaUploads else { return }
            for (blockID, item) in zip(insertedIDs, items) {
                mediaUploads.start(
                    item.source, into: blockID, slot: MediaBlock.Slot(node: item.node, url: ""), in: session)
            }
        }
    }

    /// "Visible" means outside a collapsed toggle; `topBlockID` (the block at the top of the
    /// viewport) starts the search there instead of at the top of the document.
    func placeCaretInFirstVisibleBlock(from topBlockID: String? = nil) {
        let start = topBlockID.flatMap { surface.rangeIndex.position(for: $0) } ?? 0
        let isTextBlock = { (i: Int) in
            !self.surface.isHidden(position: i) && !AttributedDocumentProjection.isPlaceholder(self.surface.blocks[i])
        }
        let index =
            surface.blocks.indices[start...].first(where: isTextBlock)
            ?? surface.blocks.indices.first(where: isTextBlock)
            ?? surface.blocks.indices.first { !surface.isHidden(position: $0) }
        if let index { show(NSRange(location: surface.rangeIndex.entries[index].textRange.location, length: 0)) }
    }

    @discardableResult
    private func dropPendingSeedInput() -> Bool {
        guard !intents.isEmpty else { return false }
        let dropped = intents
        intents = []
        settleDroppedMoveIntents(dropped)
        return true
    }

    private var holdsTypedKeys: Bool {
        intents.contains { if case .insert = $0 { true } else { false } }
    }

    /// Seeds an empty writable root document with one empty paragraph when the
    /// body begins editing, deferring to `drain()` if input is busy or resetting.
    @discardableResult
    func seedEmptyParagraphIfNeeded() -> Bool {
        guard surface.blocks.isEmpty, let view, view.isEditable, !isFrozen, !isDetached,
            tableMove == nil, sourceKind == nil,
            let session, session.table == nil, session.column == nil, session.source == nil,
            !session.hasUnsupportedRoot, session.canType, session.isWritable
        else {
            pendingSeed = false
            return false
        }
        guard !isBusy, !compositionOwnsView else {
            pendingSeed = view.isFirstResponder || holdsTypedKeys
            return false
        }
        pendingSeed = false
        return postBarrier(
            "", .seedEmptyParagraph(newID: UUID().uuidString), refusal: nil, placement: .caret,
            undoBefore: false, undoAfter: false,
            retry: again { [weak self] in self?.seedEmptyParagraphIfNeeded() ?? false })
    }

    private func postBarrier(
        _ blockID: String, _ kind: NativeEditCommand.Kind, refusal: L10nKey?, placement: Barrier.Placement,
        undoBefore: Bool, undoAfter: Bool, retry: (() -> Bool)?, readsSelection: Bool = false,
        requestedSource: NativeSourceRequest? = nil, onSettled: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard !hasActiveBarrier else { return false }
        let command = NativeEditCommand(id: UUID(), baseRevision: canonicalRevision, blockID: blockID, kind: kind)
        guard
            post(
                .command(
                    ReplicaCommand(
                        surfaceID: surfaceID, epoch: epoch, predicted: false, command: command, undoBefore: undoBefore,
                        undoAfter: undoAfter)))
        else { return false }
        barrier = Barrier(
            id: command.id, refusal: refusal, placement: placement, retry: retry,
            origin: readsSelection ? blockSelection() : nil, requestedSource: requestedSource,
            onSettled: onSettled)
        switch kind {
        case .moveBlock:
            barrier?.movesBlock = true
            barrier?.isDragMove = true
        case .moveUp, .moveDown, .join:
            barrier?.movesBlock = true
        case .seedEmptyParagraph:
            barrier?.isSeed = true
        default: break
        }
        barrierShown = []
        userSelection = nil
        lastCommandID = command.id
        if undoAfter { typingCaret = nil }
        return true
    }

    // MARK: - Marks

    /// Typing's marks: an explicit set, a pending toggle, or ProseMirror's
    /// marks at the caret (or across the replaced range). Nil when that is
    /// what Yjs inherits anyway, so plain typing writes what it always did.
    private func typingMarks(_ explicit: [TextMark]?, runs: [InlineRun], _ range: Range<Int>) -> [TextMark]? {
        let marks =
            explicit ?? pendingTypingMarks
            ?? (range.isEmpty
                ? NativeMarkSelection.typing(runs, at: range.lowerBound)
                : NativeMarkSelection.typing(runs, replacing: range))
        return NativeMarkSelection.same(marks, NativeMarkSelection.inherited(runs, at: range.lowerBound)) ? nil : marks
    }

    private var canEdit: Bool {
        guard let view else { return false }
        return view.isEditable && !isFrozen && !isDetached && !compositionOwnsView
    }

    var canFormat: Bool {
        sourceKind == nil && canEdit
    }

    /// Checkboxes remain interactive in Reading mode for writable documents
    /// without unlocking general text editing.
    var canToggleCheckbox: Bool {
        sourceKind == nil && view != nil && !isFrozen && !isDetached && !compositionOwnsView
            && (session?.isWritable ?? true)
    }

    /// Clears transient editing UI state when leaving Editing mode.
    func endEditingMode() {
        slashMenuQuery = nil
        slashToken = nil
        slashBlockID = nil
        dismissedSlashBlockID = nil
        slashMenuHighlight = nil
        activeInlineTrigger = nil
        slashPageLinkSession = nil
        dismissedInlineTrigger = nil
        inlinePickerHighlight = nil
        pendingTypingMarks = nil
        activeMarks = []
        caretStyle = nil
        typingCaret = nil
        pendingSeed = false
        isEditingBlurred = false
        var keptIntents: [Intent] = []
        var droppedMoves: [Intent] = []
        for intent in intents {
            switch intent {
            case .insert, .deleteBackward: keptIntents.append(intent)
            case .moveBlock: droppedMoves.append(intent)
            }
        }
        intents = keptIntents
        finishesInputAfterEditing = !keptIntents.isEmpty || barrier != nil
        view?.blockDragController?.invalidatePendingDropFeedback()
        view?.blockDragController?.cancelDrag()
        view?.blockDragController?.updateHandle()
        settleDroppedMoveIntents(droppedMoves)
    }

    var canEditForTextDrop: Bool {
        canEdit
    }

    private var hasPendingMoveBlock: Bool {
        barrier?.isDragMove == true
            || intents.contains {
                if case .moveBlock = $0 { true } else { false }
            }
    }

    var canReorderBlocks: Bool {
        canFormat && !hasPendingMoveBlock && tableMove == nil && tableKey == nil
    }

    /// The visible single block containing the caret or selection, or `nil`
    /// across multiple blocks, while composing, or when editing is unavailable.
    func caretBlockID() -> String? {
        blockActionTarget()
    }

    var canAcceptMediaDrop: Bool {
        canFormat && !isBusy && tableMove == nil && tableKey == nil && mediaUploads?.canStartAnyUpload == true
    }

    /// Synchronous Edit-menu capability check that avoids reading `UIPasteboard` item contents.
    func canPasteFromPasteboard() -> Bool {
        guard canEdit else { return false }
        if tableMove != nil || tableKey != nil {
            return pasteboard.hasStrings
                || pasteboard.contains(pasteboardTypes: [
                    BlockNoteSubtreePayload.pasteboardType,
                    BlockNoteInlinePayload.pasteboardType,
                    TableClipboard.htmlType,
                ])
        }
        if sourceKind != nil {
            return pasteboard.hasStrings
        }
        if pasteboard.hasStrings
            || pasteboard.hasURLs
            || pasteboard.hasImages
            || pasteboard.contains(pasteboardTypes: [
                BlockNoteSubtreePayload.pasteboardType,
                BlockNoteInlinePayload.pasteboardType,
                TableClipboard.htmlType,
            ])
        {
            return true
        }
        return pasteboard.contains(pasteboardTypes: NativeMediaDropPaste.pasteboardMediaIdentifiers)
    }

    /// Synchronous capability check for Paste and Match Style (`pasteAndMatchStyle:` / ⌘⇧V).
    func canPastePlainTextFromPasteboard() -> Bool {
        guard canEdit else { return false }
        return Self.hasPlainText(pasteboard)
    }

    /// Republishes `activeMarks` and the caret's typing attributes (what UIKit
    /// shows marked text with), after a selection change or a patch.
    func refreshSelectionMarks() {
        guard let view, !compositionOwnsView else { return }
        // The edit menu and VoiceOver ask synchronously: have the answer ready.
        if let id = blockActionTarget(), availability[id]?.revision != structureRevision { requestAvailability(id) }
        let range = view.selectedRange
        let index = surface.rangeIndex
        var marks: [TextMark] = []
        var block: BlockSnapshot?
        var caretOffset = 0
        if range.length > 0 {
            marks = NativeMarkSelection.common(in: surface.blocks, index: index, range: range) ?? []
        } else if let caret = index.textPosition(atUTF16: range.location),
            !AttributedDocumentProjection.isPlaceholder(surface.blocks[caret.position])
        {
            block = surface.blocks[caret.position]
            caretOffset = caret.offset
            marks =
                pendingTypingMarks ?? NativeMarkSelection.typing(surface.blocks[caret.position].runs, at: caret.offset)
        }
        if marks != activeMarks { activeMarks = marks }
        let markable = !selectionTakesNoMarks(range) && !coversOnlyInlineObjects(range)
        if markable != takesMarks { takesMarks = markable }
        let style = styleAtCaret()
        if style != caretStyle { caretStyle = style }
        if let dismissed = dismissedSlashBlockID {
            let dismissedBlock = surface.blocks.first {
                $0.id == dismissed && !AttributedDocumentProjection.isPlaceholder($0)
            }
            if dismissedBlock.map(Self.hasSlashOpener) != true {
                dismissedSlashBlockID = nil
            }
        }
        let previousSlashBlockID = slashBlockID
        let rawSlashToken =
            sourceKind == nil
            ? block.flatMap { $0.isLocked ? nil : Self.slashToken(in: $0, caret: caretOffset) } : nil
        if let block, let token = rawSlashToken, dismissedSlashBlockID != block.id {
            slashToken = token
            slashBlockID = block.id
        } else {
            slashToken = nil
            slashBlockID = nil
        }
        let query = block.flatMap { block in
            slashToken.map { String(decoding: Array(text(of: block).utf16)[1..<$0.upperBound], as: UTF16.self) }
        }
        if query != slashMenuQuery || slashBlockID != previousSlashBlockID {
            slashMenuQuery = query
            slashMenuHighlight = nil
        }
        refreshInlinePicker(block: block, caretOffset: caretOffset, marks: marks, selectionRange: range)
        guard range.length == 0, let block else { return }
        var typing = view.typingAttributes
        for key in [NSAttributedString.Key.underlineStyle, .strikethroughStyle, .backgroundColor] { typing[key] = nil }
        typing.merge(AttributedDocumentProjection.markAttributes(block: block, marks: marks, traits: surface.traits)) {
            $1
        }
        typing[.link] = nil
        // UIKit keeps the old block's paragraph style when the block changes type under a still caret.
        if let start = index.entry(for: block.id)?.range.location, start < view.textStorage.length {
            typing[.paragraphStyle] = view.textStorage.attribute(.paragraphStyle, at: start, effectiveRange: nil)
        }
        view.typingAttributes = typing
    }

    /// Bold, italic, underline, strike or code. Over a selection, one durable
    /// command: off when every character has it, otherwise on everywhere (a
    /// mixed run turns all on). At a caret it only changes what typing carries.
    @discardableResult
    func toggleMark(_ key: String) -> Bool {
        let isOn = activeMarks.contains { $0.key == key }
        return setMark(key, value: isOn ? nil : "{}")
    }

    /// A text or background colour by BlockNote name; nil removes it.
    @discardableResult
    func setColor(_ key: String, name: String?) -> Bool {
        setMark(key, value: name.map(NativeMark.colorValue))
    }

    private func setMark(_ key: String, value: String?) -> Bool {
        guard let view, canFormat else { return false }
        let range = view.selectedRange
        guard range.length > 0 else {
            guard !selectionTakesNoMarks(range) else { return false }
            var marks = activeMarks.filter { $0.key != key }
            if let value { marks.append(TextMark(key: key, valueJSON: value)) }
            pendingTypingMarks = marks
            refreshSelectionMarks()
            return true
        }
        guard !coversOnlyInlineObjects(range) else { return false }
        return applyMarks([TextMark(key: key, valueJSON: value ?? "null")], over: range)
    }

    /// The caret or the whole selection is in blocks that keep no marks: code, and those with no text
    /// of their own here (a divider, media, a table, a diagram).
    private func selectionTakesNoMarks(_ range: NSRange) -> Bool {
        let index = surface.rangeIndex
        // The caret at the very end of the document belongs to the last block (`caretEntry`).
        guard
            let start = index.textPosition(atUTF16: range.location)?.position
                ?? (range.location == index.length ? index.entries.indices.last : nil)
        else { return false }
        var last = start
        if range.length > 0, let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: true) {
            // Ending at a block's start selects none of it, as the engine has it.
            last = max(start, end.offset == 0 ? end.position - 1 : end.position)
        }
        return surface.blocks[start...last].allSatisfy {
            $0.node == "codeBlock" || MediaBlock.contentless.contains($0.node)
                || AttributedDocumentProjection.isPlaceholder($0)
        }
    }

    private func coversOnlyInlineObjects(_ range: NSRange) -> Bool {
        let index = surface.rangeIndex
        guard range.length > 0, let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: true)
        else { return false }
        var sawInline = false
        for position in start.position...end.position {
            let block = surface.blocks[position]
            guard !AttributedDocumentProjection.isPlaceholder(block) else { continue }
            let lower = position == start.position ? start.offset : 0
            let upper = position == end.position ? end.offset : index.entries[position].textRange.length
            let selected = lower..<max(lower, upper)
            var offset = 0
            for run in block.runs {
                let len = (run.text as NSString).length
                let runRange = offset..<(offset + len)
                offset += len
                guard runRange.overlaps(selected) else { continue }
                if run.inlineObject == nil { return false }
                sawInline = true
            }
        }
        return sawInline
    }

    private func applyMarks(_ attributes: [TextMark], over range: NSRange) -> Bool {
        let index = surface.rangeIndex
        guard let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: true)
        else {
            noticeKey = .native_editor_range_unavailable
            return false
        }
        guard !touchesFoldedContent(start.position, end.position) else {
            noticeKey = .native_editor_range_unavailable
            return false
        }
        let command = NativeMarkCommand(
            startOffset: start.offset, endBlockID: index.entries[end.position].blockID, endOffset: end.offset,
            attributes: attributes)
        return applyStructural(
            index.entries[start.position].blockID, .marks(command), refusal: .native_editor_range_unavailable,
            keeping: range, retry: again(at: range) { [weak self] in self?.applyMarks(attributes, over: $0) ?? false })
    }

    /// What the link sheet edits: the selection (its link when the whole
    /// selection is one), or the link around a caret, or a new link at it.
    func linkTarget() -> NativeLinkTarget? {
        guard let view, canFormat else { return nil }
        let range = view.selectedRange
        guard !selectionTakesNoMarks(range) else { return nil }
        if range.length > 0 {
            guard !NativeClipboard.touchesInlineObject(range, surface: surface) else { return nil }
            let href = (NativeMarkSelection.common(in: surface.blocks, index: surface.rangeIndex, range: range) ?? [])
                .first { $0.key == NativeMark.link }.flatMap { YBlockProjection.linkHref(from: $0.valueJSON) }
            let label = NativeClipboard.plainText(for: range, surface: surface, serverOrigin: serverOrigin) ?? ""
            return NativeLinkTarget(range: range, label: label, href: href, revision: canonicalRevision)
        }
        guard let entry = surface.rangeIndex.entry(atUTF16: range.location),
            let position = surface.rangeIndex.position(for: entry.blockID),
            !AttributedDocumentProjection.isPlaceholder(surface.blocks[position])
        else { return nil }
        let offset = range.location - entry.textRange.location
        guard let link = NativeMarkSelection.linkRange(surface.blocks[position].runs, at: offset) else {
            return NativeLinkTarget(
                range: range, label: "", href: nil, revision: canonicalRevision, caretBlock: entry.blockID)
        }
        let linkRange = NSRange(location: entry.textRange.location + link.range.lowerBound, length: link.range.count)
        let label = NativeClipboard.plainText(for: linkRange, surface: surface, serverOrigin: serverOrigin) ?? ""
        return NativeLinkTarget(range: linkRange, label: label, href: link.href, revision: canonicalRevision)
    }

    /// What the sheet opened on, as the document has it now. A peer's edit while the sheet was open moves
    /// or rewrites the text, and the sheet's range is from before.
    private func relocated(_ target: NativeLinkTarget) -> NativeLinkTarget? {
        // Nothing changed while the sheet was open and its range still reads the same: it is exact.
        // (A prediction rolled back or typed meanwhile moves text without a new revision.)
        let text = NativeClipboard.plainText(for: target.range, surface: surface, serverOrigin: serverOrigin) ?? ""
        let block = surface.rangeIndex.entry(atUTF16: target.range.location)?.blockID
        if target.revision == canonicalRevision, text == target.label,
            target.caretBlock == nil || target.caretBlock == block
        {
            return target
        }
        // The selection follows a peer's edits, so it names the same text wherever that text is now.
        // A caret has no text: it must still be in its block, not where a deleted block left it.
        if let now = linkTarget(), now.label == target.label, now.href == target.href,
            now.caretBlock == target.caretBlock
        {
            return now
        }
        noticeKey = .native_editor_range_unavailable
        return nil
    }

    /// Saves the sheet. False keeps it open (the address is not a link, or nothing can be formatted
    /// now); a refusal closes it with a notice. An unchanged label is one mark command; a new or
    /// edited label is typed with the link (one block only).
    @discardableResult
    func applyLink(label: String, url: String, to target: NativeLinkTarget) -> Bool {
        guard canFormat, let href = sanitizedLinkURL(url) else { return false }
        guard let target = relocated(target) else { return true }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.isEmpty ? href : trimmed
        let mark = TextMark(key: NativeMark.link, valueJSON: NativeMark.linkValue(href))
        if target.range.length > 0, text == target.label.trimmingCharacters(in: .whitespacesAndNewlines) {
            _ = applyMarks([mark], over: target.range)
            return true
        }
        guard let entry = surface.rangeIndex.entry(atUTF16: target.range.location),
            let position = surface.rangeIndex.position(for: entry.blockID),
            NSMaxRange(target.range) <= NSMaxRange(entry.textRange)
        else {
            noticeKey = .native_editor_range_unavailable
            return true
        }
        let offset = target.range.location - entry.textRange.location
        let runs = surface.blocks[position].runs
        let around =
            target.range.length == 0
            ? NativeMarkSelection.typing(runs, at: offset)
            : NativeMarkSelection.typing(runs, replacing: offset..<(offset + target.range.length))
        _ = replace(range: target.range, with: text, marks: around.filter { $0.key != NativeMark.link } + [mark])
        return true
    }

    @discardableResult
    func removeLink(_ target: NativeLinkTarget) -> Bool {
        guard canFormat, target.range.length > 0, let target = relocated(target) else { return false }
        return applyMarks([TextMark(key: NativeMark.link, valueJSON: "null")], over: target.range)
    }

    // MARK: - Block props and types

    /// Ticks or unticks a checklist item: one durable `checked` prop command
    /// (BlockNote's `updateBlock`), never a type change. Selection stays put in
    /// Editing mode and is left untouched in Reading mode.
    @discardableResult
    func toggleCheckbox(blockID: String) -> Bool {
        guard let block = block(blockID), block.node == "checkListItem" else { return false }
        let checked = block.props.contains(ProjectedProp(key: "checked", value: .bool(true)))
        return setProps(blockID, [ProjectedProp(key: "checked", value: .bool(!checked))], allowWhileReadOnly: true)
    }

    /// A code block's language, as one prop command.
    @discardableResult
    func setCodeLanguage(blockID: String, language: String) -> Bool {
        guard block(blockID)?.node == "codeBlock" else { return false }
        return setProps(blockID, [ProjectedProp(key: "language", value: .string(language))])
    }

    /// The number a numbered list starts at (its first item's `start`); nil
    /// unsets it, so the list counts from 1.
    @discardableResult
    func setNumberStart(blockID: String, start: Int?) -> Bool {
        guard block(blockID)?.node == "numberedListItem" else { return false }
        return setProps(blockID, [ProjectedProp(key: "start", value: start.map { .int($0) } ?? .undefined)])
    }

    /// A callout's emoji, as one prop command.
    @discardableResult
    func setCalloutEmoji(blockID: String, emoji: String) -> Bool {
        guard block(blockID)?.node == "callout" else { return false }
        return setProps(blockID, [ProjectedProp(key: "emoji", value: .string(emoji))])
    }

    /// The slash menu's choice: the "/query" paragraph becomes that block
    /// type, the query removed, as one durable command. Items the native
    /// editor cannot author yet (photo, file) are not offered.
    @discardableResult
    func applySlashItem(_ item: SlashMenuItem) -> Bool { apply(item, styledAt: nil) }

    /// The formatting bar's style menu: the caret block becomes that type, or the item's block
    /// lands after it — the slash menu's path with no "/query" to consume, one command either way.
    /// The caret comes along, since nothing is deleted behind it.
    @discardableResult
    func applyStyleItem(_ item: SlashMenuItem) -> Bool {
        guard canApplyStyleItem(item), let view, let entry = caretEntry else { return false }
        return apply(item, styledAt: view.selectedRange.location - entry.textRange.location)
    }

    /// What the style menu needs to know about the caret's block. Published with `activeMarks`, so
    /// the bar and the Mac's Format menu follow the caret from block to block.
    struct CaretStyle: Equatable {
        /// The block's own type as the menu's item id, for the checkmark; nil when it is none of them.
        let itemID: String?
        /// A prose block, which can change type and stand before an insert. Code cannot.
        let isProse: Bool
        /// A top-level block with nothing nested in it, the only kind a table or a media block follows.
        let isPlainRoot: Bool
        let isRoot: Bool
        /// Mentions, page links or inline math, which a code block cannot hold.
        let hasChips: Bool

        /// Whether this item can act on such a block, so the menus dim what the engine would refuse.
        func offers(_ item: SlashMenuItem) -> Bool {
            guard isProse else { return false }
            switch item.action {
            case .table, .media: return isPlainRoot
            case .columns: return isRoot
            case .convert(.codeBlock): return !hasChips
            default: return true
            }
        }
    }

    /// Whether the style menu can act now: a caret in a prose block, in an editor that can write,
    /// outside a table cell — and no selection, since no command converts several blocks at once.
    var canApplyStyle: Bool { caretStyle?.isProse == true && canFormat && tableMove == nil && caretEntry != nil }

    func canApplyStyleItem(_ item: SlashMenuItem) -> Bool {
        canApplyStyle && caretStyle?.offers(item) == true
    }

    /// The type the caret block already is, as the style menu's item id.
    var caretStyleItemID: String? { caretStyle?.itemID }

    private func styleAtCaret() -> CaretStyle? {
        guard let entry = caretEntry, let position = surface.rangeIndex.position(for: entry.blockID) else {
            return nil
        }
        let blocks = surface.blocks
        let block = blocks[position]
        let isRoot = block.depth == 0
        let hasNested = position + 1 < blocks.count && blocks[position + 1].depth > block.depth
        return CaretStyle(
            itemID: nativeTextStyleCurrentID(node: block.node, props: block.props, items: Self.slashItems),
            isProse: block.node != "codeBlock"
                && Self.slashItems.contains { Self.slashType($0.action)?.node == block.node }
                && !block.isOpaque && !block.isLocked,
            isPlainRoot: isRoot && !hasNested, isRoot: isRoot, hasChips: block.hasInlineObjects)
    }

    /// The caret's block. The range index gives an offset of `length` no owner, so the caret at the
    /// very end of the document belongs to the last block, as `mediaInsertionTarget` has it.
    private var caretEntry: ProjectionRangeIndex.Entry? {
        guard let view, view.selectedRange.length == 0 else { return nil }
        return surface.rangeIndex.entry(atUTF16: view.selectedRange.location)
            ?? (view.selectedRange.location == surface.rangeIndex.length ? surface.rangeIndex.entries.last : nil)
    }

    /// `styledAt` is the caret in the block for the style menu (nil for the slash menu): there is no
    /// token to remove, and an inline chip goes at the caret.
    private func apply(_ item: SlashMenuItem, styledAt caret: Int?) -> Bool {
        slashMenuHighlight = nil
        // What the command consumes: the "/query" token, or nothing (the caret for an inline chip).
        let removing = caret.map { _ in 0..<0 } ?? slashToken
        let replacing = caret.map { $0..<$0 } ?? slashToken
        let retry = again { [weak self] in self?.apply(item, styledAt: caret) ?? false }
        if case .linkPage = item.action {
            // The picker needs the "/query" it consumes: the style menu never offers it.
            guard caret == nil, inlinePickerSource?.canInsertPageLink() == true,
                let view, canFormat, view.selectedRange.length == 0, let token = slashToken,
                let entry = caretEntry
            else { return false }
            let docRange = NSRange(location: entry.textRange.location + token.lowerBound, length: token.count)
            let anchor = token.lowerBound
            let beforeCommand = lastCommandID
            guard replace(range: docRange, with: "", marks: []) else { return false }
            if barrier != nil, lastCommandID != beforeCommand, let commandID = lastCommandID {
                pendingSlashPageLink = (commandID: commandID, blockID: entry.blockID, anchor: anchor)
            } else {
                slashPageLinkSession = SlashPageLinkSession(blockID: entry.blockID, anchor: anchor)
                refreshInlinePicker()
            }
            return true
        }
        // A source block (`mathBlock`/`diagram`) or inline `<math>` chip (PR14).
        if case .source(let node) = item.action {
            guard let view, canFormat, view.selectedRange.length == 0, let token = removing,
                let entry = caretEntry,
                let position = surface.rangeIndex.position(for: entry.blockID)
            else { return false }
            let newID = UUID().uuidString
            let block = surface.blocks[position]
            let replaces = block.node == "paragraph" && text(of: block).utf16.count == token.count
            let insertedID = replaces ? entry.blockID : newID
            return applyStructural(
                entry.blockID, .insertSourceBlock(node: node, newID: newID, removing: token),
                refusal: .native_editor_input_unavailable, retry: retry, readsSelection: true,
                requestedSource: node == SourceBlock.mathBlock ? .block(blockID: insertedID) : nil)
        }
        if case .inlineMath = item.action {
            guard let view, canFormat, view.selectedRange.length == 0, let replacing, let entry = caretEntry
            else { return false }
            return applyStructural(
                entry.blockID, .insertInlineMath(replacing: replacing, source: "", trailingSpace: true),
                refusal: .native_editor_input_unavailable, retry: retry, readsSelection: true,
                requestedSource: .inlineMath(blockID: entry.blockID, utf16Offset: replacing.lowerBound))
        }
        // A media block (PR13a): in place of the emptied paragraph or after
        // it, then its inspector (`requestedMedia`) uploads or links the file.
        if case .media(let node) = item.action {
            guard let view, canFormat, view.selectedRange.length == 0, let token = removing,
                let entry = caretEntry,
                let position = surface.rangeIndex.position(for: entry.blockID)
            else { return false }
            let ids = [UUID().uuidString, UUID().uuidString]
            let block = surface.blocks[position]
            let replaces = block.node == "paragraph" && text(of: block).utf16.count == token.count
            let posted = applyStructural(
                entry.blockID, .insertMedia(node: node, ids: ids, removing: token),
                refusal: .native_editor_input_unavailable,
                retry: retry, readsSelection: true)
            if posted { requestedMedia = replaces ? entry.blockID : ids[0] }
            return posted
        }
        // A column (PR12a) / divider (G10): the engine decides replace or insert after.
        if case .convert(.divider) = item.action {
            guard let view, canFormat, view.selectedRange.length == 0, let token = removing,
                let entry = caretEntry
            else { return false }
            let ids = [UUID().uuidString, UUID().uuidString]
            return applyStructural(
                entry.blockID, .insertDivider(ids: ids, removing: token),
                refusal: .native_editor_input_unavailable,
                retry: retry, readsSelection: true)
        }
        // A column group (PR12b): the engine decides replace or insert after; one id spare either way.
        if case .columns(let count) = item.action {
            guard let view, canFormat, view.selectedRange.length == 0, let token = removing,
                let entry = caretEntry
            else { return false }
            let ids = (0...(2 * count)).map { _ in UUID().uuidString }
            return applyStructural(
                entry.blockID, .insertColumns(count: count, ids: ids, removing: token),
                refusal: .native_editor_input_unavailable,
                retry: retry, readsSelection: true)
        }
        // A table (B7): the engine decides replace or insert after, and its shape.
        if case .table = item.action {
            guard let view, canFormat, view.selectedRange.length == 0, let token = removing,
                let entry = caretEntry
            else { return false }
            let ids = [UUID().uuidString, UUID().uuidString]
            return applyStructural(
                entry.blockID, .insertTable(ids: ids, removing: token),
                refusal: .native_editor_input_unavailable,
                retry: retry, readsSelection: true)
        }
        guard let view, canFormat, view.selectedRange.length == 0, let token = removing,
            let type = Self.slashType(item.action),
            let entry = caretEntry
        else { return false }
        return applyStructural(
            entry.blockID, .blockType(node: type.node, props: type.props, removing: token),
            refusal: .native_editor_input_unavailable, retry: retry, readsSelection: true,
            // Nothing is deleted, so the caret stays where it was in the block, which keeps its id.
            placement: caret.map { .remapping(blockID: entry.blockID, offset: $0, length: 0) })
    }

    /// The formatting bar's Attach choice: an empty media block where a pasted one would go
    /// (`mediaInsertionTarget`), then its inspector (`requestedMedia`) uploads or links the file.
    @discardableResult
    func insertMediaBlock(node: String) -> Bool {
        // The menu's enabled state may predate a caret move: say why nothing happened.
        guard canInsertMediaBlock, let target = mediaInsertionTarget() else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        // Open the inspector only once the block exists: a refused or stale-then-failed insert opens nothing.
        return insertMediaBatch(nodes: [node], at: target.blockID, placement: target.placement) { [weak self] ids in
            guard let self, let id = ids.first, self.surface.rangeIndex.entry(for: id) != nil else { return }
            self.requestedMedia = id
        }
    }

    /// Whether the Attach button can insert a media block now: a writable surface, whatever block
    /// the caret or selection is in, except a table cell.
    var canInsertMediaBlock: Bool {
        canFormat && barrier == nil && tableMove == nil && tableKey == nil && mediaInsertionTarget() != nil
    }

    /// A paragraph starting with "/" and the caret after it, with no
    /// whitespace between: that "/query" is the command. Only the token is
    /// consumed, as BlockNote's suggestion menu does, so "/h1Notes" keeps
    /// "Notes".
    private static func slashToken(in block: BlockSnapshot, caret: Int) -> Range<Int>? {
        let units = Array(block.runs.map(\.text).joined().utf16)
        guard block.node == "paragraph", caret >= 1, caret <= units.count, units.first == 0x2F,
            !String(decoding: units[1..<caret], as: UTF16.self).contains(where: \.isWhitespace)
        else { return nil }
        return 0..<caret
    }

    private static func hasSlashOpener(in block: BlockSnapshot) -> Bool {
        guard block.node == "paragraph", !block.isLocked else { return false }
        return block.runs.first(where: { !$0.text.isEmpty })?.text.utf16.first == 0x2F
    }

    /// The caret's rect in the canvas's visible coordinates, for the Mac's caret-anchored slash
    /// menu (B14): nil for a selection, for a view with no caret placed, or one not in a window.
    ///
    /// `caretRect(for:)` answers in the text view's *content* coordinates — scroll offset and
    /// content insets included — and the overlay is placed in the canvas's visible space, which
    /// the text view's frame is: the bounds' origin comes off.
    var slashMenuCaretRect: CGRect? {
        guard let view, view.window != nil, view.selectedRange.length == 0,
            let position = view.position(from: view.beginningOfDocument, offset: view.selectedRange.location)
        else { return nil }
        let rect = view.caretRect(for: position)
        guard !rect.isNull, !rect.isInfinite, !rect.isEmpty else { return nil }
        return rect.offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY)
    }

    /// Where the Mac's caret-anchored menu goes, read again on every query change and on every
    /// layout pass while it is open, so scrolling moves it with the caret (B14).
    @ObservationIgnored var onSlashMenuCaretChange: ((CGRect?) -> Void)?

    /// After a layout pass of the text view: with the caret-anchored menu open, its caret has
    /// moved if the view scrolled.
    func textViewDidLayout() {
        guard slashMenuQuery != nil else { return }
        onSlashMenuCaretChange?(slashMenuCaretRect)
    }

    /// The slash items this editor can apply, in `allSlashMenuItems`' order,
    /// with the native-only toggles after Heading 3 and the checklist.
    static let slashItems =
        allSlashMenuItems.filter { $0.action == .convert(.divider) || slashType($0.action) != nil }.flatMap { item in
            switch item.id {
            case "heading3": [item, toggleHeadingSlashItem]
            case "checklist": [item, toggleListSlashItem]
            default: [item]
            }
        } + [twoColumnsSlashItem, threeColumnsSlashItem, tableSlashItem] + mediaSlashItems + sourceSlashItems

    /// Slash items offered for this surface, adding `"Link a page"` when
    /// `inlinePickerSource?.canInsertPageLink()` is enabled.
    var slashItems: [SlashMenuItem] {
        Self.slashItems + (inlinePickerSource?.canInsertPageLink() == true ? [linkPageSlashItem] : [])
    }

    /// Active slash menu state for the current caret, or `nil` when closed,
    /// dismissed, or suppressed by IME composition. A table cell has none: it shows no menu and holds
    /// no other block, so its Return, arrows and Escape stay the table's.
    var slashMenu: SlashMenuState? {
        guard canEdit, !compositionOwnsView, tableMove == nil, let query = slashMenuQuery, let blockID = slashBlockID
        else { return nil }
        let matches = filteredSlashItems(query: query, items: slashItems, titleForKey: { slashTitle?($0) })
        let index =
            slashMenuHighlight.flatMap { $0.blockID == blockID && $0.query == query ? $0.index : nil } ?? 0
        return SlashMenuState(
            query: query, matches: matches,
            highlightedIndex: min(max(0, index), max(0, matches.count - 1)))
    }

    // MARK: - Inline pickers (PR13c2)

    /// Active page-link or `@` mention picker card for the current caret, or
    /// `nil` when suppressed, dismissed, offline-idle, failed, or auto-closed.
    var inlinePicker: NativeInlinePickerPresentation? {
        guard !compositionOwnsView, let active = activeInlineTrigger, let source = inlinePickerSource else {
            return nil
        }
        let key = active.key
        let query = active.trigger.query
        switch active.trigger.kind {
        case .pageLink, .slashPageLink:
            guard source.canInsertPageLink() else { return nil }
            let matches = rankedPageLinkCandidates(
                query: query, documents: source.pageLinkCandidates(), excluding: source.excludedDocumentID)
            if shouldAutoCloseInlinePicker(query: query, matchCount: matches.count) { return nil }
            let index =
                inlinePickerHighlight.flatMap { $0.key == key && $0.query == query ? $0.index : nil } ?? 0
            return .pageLink(
                PageLinkPickerState(
                    query: query, matches: matches,
                    highlightedIndex: min(max(0, index), max(0, matches.count - 1))))
        case .mention:
            guard source.canMention() else { return nil }
            switch source.mentionState() {
            case .idle, .failed:
                return nil
            case .loading:
                return .mention(
                    NativeMentionPickerState(query: query, isLoading: true, matches: [], highlightedIndex: 0))
            case .loaded(let candidates):
                let matches = rankedMentionCandidates(query: query, candidates: candidates)
                if shouldAutoCloseInlinePicker(query: query, matchCount: matches.count, isLoading: false) {
                    return nil
                }
                let index =
                    inlinePickerHighlight.flatMap { $0.key == key && $0.query == query ? $0.index : nil } ?? 0
                return .mention(
                    NativeMentionPickerState(
                        query: query, isLoading: false, matches: matches,
                        highlightedIndex: min(max(0, index), max(0, matches.count - 1))))
            }
        }
    }

    var hasActiveInlinePicker: Bool { inlinePicker != nil }
    var hasHighlightedInlinePicker: Bool {
        inlinePicker?.hasHighlightedSelection == true || slashMenu?.highlighted != nil
    }

    func claimsInlinePickerKey(_ key: NativeInlinePickerKey) -> Bool {
        guard !compositionOwnsView else { return false }
        if let slash = slashMenu {
            // SlashMenuView hides when nothing matches, so Escape only claims while a card is shown.
            guard !slash.matches.isEmpty else { return false }
            return inlinePickerClaims(key, matchCount: slash.matches.count)
        }
        guard let picker = inlinePicker else { return false }
        return inlinePickerClaims(key, matchCount: picker.matchCount)
    }

    @discardableResult
    func handleInlinePickerKey(_ key: NativeInlinePickerKey) -> Bool {
        guard !compositionOwnsView else { return false }
        if let slash = slashMenu, let blockID = slashBlockID, !slash.matches.isEmpty,
            inlinePickerClaims(key, matchCount: slash.matches.count)
        {
            switch key {
            case .escape:
                dismissedSlashBlockID = blockID
                slashToken = nil
                slashBlockID = nil
                slashMenuQuery = nil
                slashMenuHighlight = nil
                return true
            case .up, .down:
                let next = movedInlinePickerHighlight(slash.highlightedIndex, by: key, count: slash.matches.count)
                slashMenuHighlight = SlashMenuHighlight(blockID: blockID, query: slash.query, index: next)
                return true
            }
        }
        guard let active = activeInlineTrigger, let picker = inlinePicker,
            inlinePickerClaims(key, matchCount: picker.matchCount)
        else { return false }
        switch key {
        case .escape:
            if active.trigger.kind == .slashPageLink {
                slashPageLinkSession = nil
            } else {
                dismissedInlineTrigger = active.key
            }
            inlinePickerHighlight = nil
            activeInlineTrigger = nil
            return true
        case .up, .down:
            let current: Int =
                switch picker {
                case .pageLink(let state): state.highlightedIndex
                case .mention(let state): state.highlightedIndex
                }
            let next = movedInlinePickerHighlight(current, by: key, count: picker.matchCount)
            inlinePickerHighlight = InlinePickerHighlight(
                key: active.key, query: active.trigger.query, index: next)
            return true
        }
    }

    @discardableResult
    func commitHighlightedInlinePicker() -> Bool {
        guard !compositionOwnsView else { return false }
        if let item = slashMenu?.highlighted {
            return applySlashItem(item)
        }
        guard let picker = inlinePicker else { return false }
        switch picker {
        case .pageLink(let state):
            guard let document = state.highlighted else { return false }
            return selectPageLink(document)
        case .mention(let state):
            guard let candidate = state.highlighted else { return false }
            return selectMention(candidate)
        }
    }

    @discardableResult
    func selectPageLink(_ document: Document) -> Bool {
        directInsertion = nil
        guard canEdit, let source = inlinePickerSource, source.canInsertPageLink(),
            let active = activeInlineTrigger,
            active.trigger.kind == .pageLink || active.trigger.kind == .slashPageLink,
            let entry = surface.rangeIndex.entry(for: active.blockID),
            active.trigger.range.upperBound <= entry.textRange.length
        else { return false }
        if let safeTitle = NativeInlineObject.clippedNonEmptyDisplayText(document.title) {
            source.onRecordDocumentTitle(document.id, safeTitle)
            surface.recordDocumentTitle(safeTitle, for: document.id)
        }
        let chip = NativeInlineObject.interlink(
            docID: document.id.uuidString.lowercased(), blockID: "", title: nil, disabled: false, trigger: "/")
        let docRange = NSRange(
            location: entry.textRange.location + active.trigger.range.lowerBound,
            length: active.trigger.range.count)
        guard insertInlineObject(chip, at: docRange) else { return false }
        if active.trigger.kind == .pageLink {
            dismissedInlineTrigger = active.key
        }
        slashPageLinkSession = nil
        inlinePickerHighlight = nil
        activeInlineTrigger = nil
        return true
    }

    @discardableResult
    func selectMention(_ candidate: MentionCandidate) -> Bool {
        directInsertion = nil
        guard canEdit, let source = inlinePickerSource, source.canMention(),
            let active = activeInlineTrigger,
            active.trigger.kind == .mention,
            let entry = surface.rangeIndex.entry(for: active.blockID),
            active.trigger.range.upperBound <= entry.textRange.length
        else { return false }
        let chip = NativeInlineObject.mention(userID: candidate.userID, fullName: candidate.fullName)
        let docRange = NSRange(
            location: entry.textRange.location + active.trigger.range.lowerBound,
            length: active.trigger.range.count)
        guard insertInlineObject(chip, at: docRange) else { return false }
        dismissedInlineTrigger = active.key
        inlinePickerHighlight = nil
        activeInlineTrigger = nil
        return true
    }

    private func insertInlineObject(_ object: NativeInlineObject, at docRange: NSRange) -> Bool {
        guard canEdit,
            NativeInlineObject.pastable(
                node: object.nodeName,
                props: object.canonicalProps.map { ProjectedProp(key: $0.key, value: $0.value) },
                children: object.canonicalChildren
            ) != nil,
            let start = surface.rangeIndex.textPosition(atUTF16: docRange.location),
            let end = surface.rangeIndex.textPosition(
                atUTF16: NSMaxRange(docRange), isUpperBound: docRange.length > 0),
            start.position == end.position
        else { return false }
        let position = start.position
        let block = surface.blocks[position]
        guard !AttributedDocumentProjection.isPlaceholder(block), !surface.isHidden(position: position) else {
            return false
        }
        let blockRange = start.offset..<end.offset
        return applyStructural(
            block.id, .insertInlineObject(object, replacing: blockRange),
            refusal: .native_editor_input_unavailable,
            retry: again(at: docRange) { [weak self] mapped in
                self?.insertInlineObject(object, at: mapped) ?? false
            })
    }

    func refreshInlinePicker() {
        guard let view, !compositionOwnsView else {
            if activeInlineTrigger != nil { activeInlineTrigger = nil }
            return
        }
        let range = view.selectedRange
        let index = surface.rangeIndex
        var block: BlockSnapshot?
        var caretOffset = 0
        if range.length == 0, let caret = index.textPosition(atUTF16: range.location),
            !AttributedDocumentProjection.isPlaceholder(surface.blocks[caret.position])
        {
            block = surface.blocks[caret.position]
            caretOffset = caret.offset
        }
        refreshInlinePicker(block: block, caretOffset: caretOffset, marks: activeMarks, selectionRange: range)
    }

    private func refreshInlinePicker(
        block: BlockSnapshot?, caretOffset: Int, marks: [TextMark], selectionRange: NSRange
    ) {
        if let dismissed = dismissedInlineTrigger {
            let dismissedBlock = surface.blocks.first {
                $0.id == dismissed.blockID && !AttributedDocumentProjection.isPlaceholder($0)
            }
            let keepDismissed =
                dismissedBlock.map {
                    hasInlineOpener(in: $0, key: dismissed) || Self.hasInlineObject(in: $0, at: dismissed.anchor)
                } ?? false
            if !keepDismissed {
                dismissedInlineTrigger = nil
            }
        }
        if let source = inlinePickerSource, case .failed(let failedKey) = source.mentionState() {
            let failedBlock = surface.blocks.first {
                $0.id == failedKey.blockID && !AttributedDocumentProjection.isPlaceholder($0)
            }
            if failedBlock.map({ !hasInlineOpener(in: $0, key: failedKey) }) ?? true {
                source.clearMentionFailure()
            }
        }
        if view?.isFirstResponder == true { isEditingBlurred = false }
        guard let source = inlinePickerSource, canEdit, sourceKind == nil, !isEditingBlurred,
            selectionRange.length == 0, slashToken == nil,
            let block, !surface.isHidden(blockID: block.id)
        else {
            slashPageLinkSession = nil
            if activeInlineTrigger != nil { activeInlineTrigger = nil }
            return
        }
        var slashAnchor: Int?
        if let session = slashPageLinkSession {
            if session.blockID == block.id && caretOffset >= session.anchor {
                slashAnchor = session.anchor
            } else {
                slashPageLinkSession = nil
            }
        }
        var detected = nativeInlineTrigger(
            in: block, caret: caretOffset, slashSessionAnchor: slashAnchor, activeMarks: marks)
        if slashPageLinkSession != nil, detected?.kind != .slashPageLink {
            slashPageLinkSession = nil
        }
        if let trigger = detected {
            switch trigger.kind {
            case .pageLink, .slashPageLink:
                if !source.canInsertPageLink() {
                    detected = nil
                    slashPageLinkSession = nil
                }
            case .mention:
                if !source.canMention() { detected = nil }
            }
        }
        if let trigger = detected {
            let key = InlineTriggerKey(blockID: block.id, kind: trigger.kind, anchor: trigger.anchor)
            if dismissedInlineTrigger == key { detected = nil }
        }
        if let trigger = detected {
            let next = ActiveInlineTrigger(blockID: block.id, trigger: trigger)
            if activeInlineTrigger != next {
                if activeInlineTrigger?.key != next.key || activeInlineTrigger?.trigger.query != next.trigger.query {
                    inlinePickerHighlight = nil
                }
                activeInlineTrigger = next
            }
            if trigger.kind == .mention {
                let key = next.key
                switch source.mentionState() {
                case .idle:
                    source.requestMentions(key)
                case .failed(let failedKey) where failedKey != key:
                    source.requestMentions(key)
                default:
                    break
                }
            }
        } else if activeInlineTrigger != nil {
            activeInlineTrigger = nil
            inlinePickerHighlight = nil
        }
    }

    private func cancelEmptySlashPageLinkOnBackspace(caretLocation: Int) -> Bool {
        guard !compositionOwnsView, sourceKind == nil,
            let session = slashPageLinkSession,
            let entry = surface.rangeIndex.entry(atUTF16: caretLocation),
            entry.blockID == session.blockID,
            caretLocation - entry.textRange.location == session.anchor
        else { return false }
        slashPageLinkSession = nil
        inlinePickerHighlight = nil
        refreshInlinePicker()
        return true
    }

    private func adjustSlashPageLinkSession(for patch: BlockPatch) {
        guard var session = slashPageLinkSession else { return }
        for change in patch.changes {
            switch change {
            case .text(let id, let deltas) where id == session.blockID:
                guard let mapped = TextDelta.rebase(range: session.anchor..<session.anchor, assoc: 1, through: deltas)
                else {
                    slashPageLinkSession = nil
                    return
                }
                session.anchor = mapped.lowerBound
            case .replaceBlock(let id, let newBlock) where id == session.blockID:
                if block(id).map(text(of:)) != text(of: newBlock) {
                    slashPageLinkSession = nil
                    return
                }
            case .remove(let ids) where ids.contains(session.blockID):
                slashPageLinkSession = nil
                return
            case .reset:
                slashPageLinkSession = nil
                return
            default:
                break
            }
        }
        slashPageLinkSession = session
    }

    private static func hasInlineObject(in block: BlockSnapshot, at utf16Offset: Int) -> Bool {
        guard utf16Offset >= 0 else { return false }
        var offset = 0
        for run in block.runs {
            let length = run.text.utf16.count
            if offset == utf16Offset, run.inlineObject != nil {
                return true
            }
            offset += length
            if offset > utf16Offset { return false }
        }
        return false
    }

    /// The block type a slash-menu item converts to, shared with the formatting bar's style
    /// menu (`NativeTextStyleMenu`), which splits and marks the same list.
    static func slashType(_ action: SlashMenuAction) -> (node: String, props: [ProjectedProp])? {
        if case .toggle(let heading) = action {
            // BlockNote's "Toggle List" and "Toggle Heading" (level 1) items.
            return heading
                ? (
                    "heading",
                    [
                        ProjectedProp(key: "level", value: .int(1)),
                        ProjectedProp(key: "isToggleable", value: .bool(true)),
                    ]
                )
                : ("toggleListItem", [])
        }
        guard case .convert(let kind) = action else { return nil }
        switch kind {
        case .paragraph: return ("paragraph", [])
        case .heading(let level): return ("heading", [ProjectedProp(key: "level", value: .int(level))])
        case .bulletItem: return ("bulletListItem", [])
        case .numberedItem: return ("numberedListItem", [])
        case .checklistItem: return ("checkListItem", [])
        case .quote: return ("quote", [])
        case .codeBlock: return ("codeBlock", [])
        default: return nil
        }
    }

    // MARK: - Media (PR13a)

    /// The media block the slash menu just made, for its inspector; the view
    /// clears it once presented.
    var requestedMedia: String?
    /// The source block or inline math chip the slash menu just made, for its
    /// focused source editor; the view clears it once presented.
    var requestedSource: NativeSourceRequest?

    /// Media block `blockID` as the surface shows it (a preview card), or nil.
    func mediaBlock(_ blockID: String) -> BlockSnapshot? {
        surface.rangeIndex.position(for: blockID).map { surface.blocks[$0] }.flatMap {
            MediaBlock.isMediaLike($0.node) ? $0 : nil
        }
    }

    /// A media block's props as one command (BlockNote's `updateBlock`);
    /// `expecting`, an upload's slot, makes it a commit the engine refuses for
    /// a block whose kind or url changed. Unchanged values write nothing.
    @discardableResult
    func setMediaProps(_ blockID: String, _ props: [ProjectedProp], expecting: MediaBlock.Slot? = nil) -> Bool {
        guard let view, canFormat, let block = mediaBlock(blockID), MediaBlock.nodes.contains(block.node) else {
            return false
        }
        let defaults = MediaBlock.schemas[block.node] ?? []
        func current(_ key: String) -> YAnyValue? {
            block.props.last { $0.key == key }?.value ?? defaults.first { $0.key == key }?.value
        }
        if expecting == nil, !props.contains(where: { current($0.key) != $0.value }) { return true }
        return applyStructural(
            blockID, .mediaProps(props, expecting: expecting),
            refusal: expecting == nil ? .native_editor_input_unavailable : .native_editor_media_upload_dropped,
            keeping: view.selectedRange,
            retry: again { [weak self] in self?.setMediaProps(blockID, props, expecting: expecting) ?? false })
    }

    /// Deletes media block `blockID` with its subtree (the inspector's Delete).
    @discardableResult
    func deleteMedia(_ blockID: String) -> Bool {
        guard canFormat, mediaBlock(blockID) != nil else { return false }
        return applyStructural(
            blockID, .deleteBlock, refusal: .native_editor_input_unavailable,
            retry: again { [weak self] in self?.deleteMedia(blockID) ?? false })
    }

    /// Unchanged values write nothing; anything else is one validated command.
    private func setProps(_ blockID: String, _ props: [ProjectedProp], allowWhileReadOnly: Bool = false) -> Bool {
        let canWrite = allowWhileReadOnly ? canToggleCheckbox : canFormat
        guard let view, canWrite, let block = block(blockID) else { return false }
        let defaults = BlockNoteWriter.nativePropSchemas[block.node] ?? []
        func current(_ key: String) -> YAnyValue? {
            block.props.last { $0.key == key }?.value ?? defaults.first { $0.key == key }?.value
        }
        guard props.contains(where: { current($0.key) != $0.value }) else { return true }
        return applyStructural(
            blockID, .props(props), refusal: .native_editor_input_unavailable,
            keeping: view.isEditable ? view.selectedRange : nil,
            retry: again { [weak self] in
                self?.setProps(blockID, props, allowWhileReadOnly: allowWhileReadOnly) ?? false
            },
            placement: view.isEditable ? nil : Barrier.Placement.none)
    }

    private func block(_ blockID: String) -> BlockSnapshot? {
        surface.rangeIndex.position(for: blockID).map { surface.blocks[$0] }.flatMap {
            AttributedDocumentProjection.isPlaceholder($0) ? nil : $0
        }
    }

    private func text(of block: BlockSnapshot) -> String { block.runs.map(\.text).joined() }

    // MARK: - Clipboard

    /// Copy puts the selection's plain text on the pasteboard, one line per
    /// block, and, when the selection is whole sibling subtrees
    /// (`NativeClipboard.wholeBlocks`), their lossless payload beside it.
    func copySelection() {
        guard let view, !compositionOwnsView, view.selectedRange.length > 0 else { return }
        let range = view.selectedRange
        let text = NativeClipboard.plainText(for: range, surface: surface, serverOrigin: serverOrigin)
        let blocks = NativeClipboard.wholeBlocks(for: range, surface: surface)
        let slices =
            blocks == nil && NativeClipboard.touchesInlineObject(range, surface: surface)
            ? NativeClipboard.inlineSlices(for: range, surface: surface) : nil
        guard text != nil || blocks != nil || slices != nil else { return }
        copy(text: text, blocks: blocks, inlineSlices: slices)
        flushCopies()
    }

    /// Cut is copy plus one range delete; a refused delete leaves the
    /// pasteboard as it was.
    @discardableResult
    func cutSelection() -> Bool {
        // A delete held behind a barrier would leave its copy unwritten.
        guard !hasActiveBarrier else {
            noticeKey = .native_editor_input_busy
            return false
        }
        guard let view, !compositionOwnsView, view.selectedRange.length > 0 else { return false }
        let range = view.selectedRange
        let text = NativeClipboard.plainText(for: range, surface: surface, serverOrigin: serverOrigin)
        let blocks = NativeClipboard.wholeBlocks(for: range, surface: surface)
        let slices =
            blocks == nil && NativeClipboard.touchesInlineObject(range, surface: surface)
            ? NativeClipboard.inlineSlices(for: range, surface: surface) : nil
        guard text != nil || blocks != nil || slices != nil else { return false }
        // Asked for before the delete removes the blocks (the mailbox is
        // ordered), written once the delete is applied.
        let copy = copy(text: text, blocks: blocks, inlineSlices: slices)
        let before = lastCommandID
        guard replace(range: view.selectedRange, with: "", holdWhenBusy: false),
            lastCommandID != before,
            let delete = lastCommandID
        else {
            pendingCopies[copy] = nil
            return false
        }
        pendingCopies[copy]?.after = delete
        return true
    }

    /// Paste priority: media/files, internal Schrift subtree payload, internal
    /// inline-slice payload, same-origin document URL interlinking, bounded
    /// `public.html` parsed to blocks, Markdown-looking plain text parsed to
    /// blocks, and finally literal plain text (`\u{FFFC}` stripped). Code
    /// blocks, source editors and targets block paste refuses stay plain.
    @discardableResult
    func pasteFromPasteboard() -> Bool {
        guard let view, view.isEditable, !compositionOwnsView, !isFrozen, !isDetached else { return false }
        let isTableCell = tableMove != nil || tableKey != nil
        if sourceKind == nil, !isTableCell {
            switch NativeMediaDropPaste.classifyPasteboard(pasteboard) {
            case .media(let providers):
                return pasteMedia(providers)
            case .textOrPayload, .empty:
                break
            }
        }
        if sourceKind == nil {
            if let payload = pasteboard.data(forPasteboardType: BlockNoteSubtreePayload.pasteboardType) {
                if view.selectedRange.length == 0, !isTableCell {
                    return pasteBlocks(payload)
                }
                return pasteBlocks(payload, replacing: view.selectedRange)
            }
            if let inlinePayload = pasteboard.data(forPasteboardType: BlockNoteInlinePayload.pasteboardType) {
                return pasteInline(inlinePayload, replacing: view.selectedRange)
            }
        }
        let plainText = Self.pasteboardPlainText(pasteboard)
        if sourceKind == nil,
            view.selectedRange.length == 0,
            case .text(let raw) = plainText, !raw.isEmpty,
            let pos = surface.rangeIndex.textPosition(atUTF16: view.selectedRange.location),
            !AttributedDocumentProjection.isPlaceholder(surface.blocks[pos.position]),
            !isCode(surface.blocks[pos.position].id),
            let interlink = NativeInlineObject.interlink(fromURLString: raw, serverOrigin: serverOrigin)
        {
            directInsertion = nil
            guard !hasActiveBarrier else {
                noticeKey = .native_editor_input_busy
                return false
            }
            let blockID = surface.blocks[pos.position].id
            let range = pos.offset..<pos.offset
            return applyStructural(
                blockID, .insertInlineObject(interlink, replacing: range),
                refusal: .native_editor_paste_unavailable,
                retry: again { [weak self] in self?.pasteFromPasteboard() ?? false }, readsSelection: true)
        }
        let plainOnly = isPlainTextOnlyTarget(for: view.selectedRange)
        var htmlFallbackToPlain = false
        var htmlTooLarge = false
        // While input is busy (a barrier, queued typing, a pending commit), paste plain text: it
        // queues behind the busy state, as before.
        let asBlocks = !plainOnly && !isBusy
        if asBlocks, pasteboard.types.contains(TableClipboard.htmlType) {
            switch Self.pasteboardHTML(pasteboard) {
            case .none:
                break
            case .tooLarge:
                htmlFallbackToPlain = true
                htmlTooLarge = true
            case .html(let html):
                do {
                    if let payload = try BlockNoteHTMLParser.payload(html) {
                        return pasteBlocks(payload, replacing: view.selectedRange)
                    }
                    htmlFallbackToPlain = true
                } catch BlockNoteHTMLParser.Error.tooLarge {
                    htmlFallbackToPlain = true
                    htmlTooLarge = true
                } catch {
                    htmlFallbackToPlain = true
                }
            }
        }
        let raw: String
        switch plainText {
        case .none:
            if htmlTooLarge { noticeKey = .native_editor_paste_too_large }
            return false
        case .tooLarge:
            noticeKey = .native_editor_paste_too_large
            return false
        case .text(let string):
            guard !string.isEmpty else {
                if htmlTooLarge { noticeKey = .native_editor_paste_too_large }
                return false
            }
            raw = string
        }
        if asBlocks, !htmlFallbackToPlain {
            do {
                if let payload = try BlockNoteMarkdownPaste.markdownPayload(raw) {
                    return pasteBlocks(payload, replacing: view.selectedRange)
                }
            } catch BlockNoteMarkdownPaste.Error.tooLarge {
                noticeKey = .native_editor_paste_too_large
                return false
            } catch {
                // Fall back to plain text on unexpected encoding errors.
            }
        }
        return pastePlainText(raw, replacing: view.selectedRange, tooLargeFallback: htmlTooLarge)
    }

    /// Pastes explicit plain text from the pasteboard literally via the
    /// plain-text replacement path (Paste and Match Style / ⌘⇧V), skipping
    /// HTML, Markdown, media and internal Schrift payloads while respecting
    /// size limits, code blocks and source editors.
    @discardableResult
    func pastePlainTextFromPasteboard() -> Bool {
        guard let view, view.isEditable, !compositionOwnsView, !isFrozen, !isDetached else { return false }
        switch Self.pasteboardPlainText(pasteboard) {
        case .none:
            return false
        case .tooLarge:
            noticeKey = .native_editor_paste_too_large
            return false
        case .text(let raw):
            guard !raw.isEmpty else { return false }
            return pastePlainText(raw, replacing: view.selectedRange)
        }
    }

    @discardableResult
    private func pastePlainText(_ raw: String, replacing range: NSRange, tooLargeFallback: Bool = false) -> Bool {
        let text = NativeClipboard.strippingObjectReplacementCharacters(raw)
        guard !text.isEmpty else {
            if tooLargeFallback { noticeKey = .native_editor_paste_too_large }
            return false
        }
        guard !NativeClipboard.isTooLarge(NativeClipboard.normalizingLineBreaks(text)) else {
            noticeKey = .native_editor_paste_too_large
            return false
        }
        return replace(range: range, with: text)
    }

    private func isPlainTextOnlyTarget(for range: NSRange) -> Bool {
        if sourceKind != nil { return true }
        let index = surface.rangeIndex
        guard let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: range.length > 0),
            start.position <= end.position
        else { return true }
        if tableMove != nil || tableKey != nil {
            return start.position != end.position || surface.blocks[start.position].isOpaque
        }
        return (start.position...end.position).contains { blockPasteRefusesBlock(surface.blocks[$0]) }
    }

    /// Targets `DocumentEngine.preparePasteSubtrees` refuses (or that stay
    /// literal by design) while plain-text replacement can still write into
    /// them: code blocks, toggles, locked-text `.lossy` blocks, and opaque or
    /// non-schema blocks.
    private func blockPasteRefusesBlock(_ block: BlockSnapshot) -> Bool {
        block.node == "codeBlock"
            || AttributedDocumentProjection.isToggle(block)
            || block.isLocked
            || block.isOpaque
            || AttributedDocumentProjection.isPlaceholder(block)
            || BlockNoteWriter.nativePropSchemas[block.node] == nil
    }

    enum PasteboardText: Equatable {
        case none
        case text(String)
        case tooLarge
    }

    static func hasPlainText(_ pasteboard: UIPasteboard) -> Bool {
        if !plainTextTypes(in: pasteboard).isEmpty {
            return true
        }
        if pasteboard.types.contains(TableClipboard.htmlType) {
            return false
        }
        return pasteboard.hasStrings
    }

    /// Reads plain text from the first `UTType.plainText` item in pasteboard order (a source
    /// app's own text precedes any form UIKit derives from HTML), size-bounded.
    static func pasteboardPlainText(_ pasteboard: UIPasteboard) -> PasteboardText {
        let plainTypes = plainTextTypes(in: pasteboard)
        if !plainTypes.isEmpty {
            for type in plainTypes {
                if let data = pasteboard.data(forPasteboardType: type) {
                    guard data.count <= NativeClipboard.maxPasteUTF16 * 4 else { return .tooLarge }
                    if let string = decodePlainText(data, type: type) {
                        guard string.utf16.count <= NativeClipboard.maxPasteUTF16 else { return .tooLarge }
                        return .text(string)
                    }
                }
                if let string = pasteboard.value(forPasteboardType: type) as? String {
                    guard string.utf16.count <= NativeClipboard.maxPasteUTF16 else { return .tooLarge }
                    return .text(string)
                }
            }
            if !pasteboard.types.contains(TableClipboard.htmlType), let string = pasteboard.string {
                guard string.utf16.count <= NativeClipboard.maxPasteUTF16 else { return .tooLarge }
                return .text(string)
            }
            return .none
        }
        if pasteboard.types.contains(TableClipboard.htmlType) {
            return .none
        }
        if let string = pasteboard.string {
            guard string.utf16.count <= NativeClipboard.maxPasteUTF16 else { return .tooLarge }
            return .text(string)
        }
        return .none
    }

    /// Plain-text types in the pasteboard's own order: the source app lists its real text first,
    /// and a form UIKit derives from HTML comes after, so explicit text wins.
    private static func plainTextTypes(in pasteboard: UIPasteboard) -> [String] {
        pasteboard.types.filter { UTType($0)?.conforms(to: .plainText) == true }
    }

    private static func decodePlainText(_ data: Data, type: String) -> String? {
        switch type {
        case UTType.utf8PlainText.identifier:
            return String(data: data, encoding: .utf8)
        case UTType.utf16PlainText.identifier, UTType.utf16ExternalPlainText.identifier:
            return String(data: data, encoding: .utf16)
                ?? String(data: data, encoding: .utf16LittleEndian)
                ?? String(data: data, encoding: .utf16BigEndian)
        default:
            if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) {
                return String(data: data, encoding: .utf16)
            }
            return String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16)
                ?? String(data: data, encoding: .isoLatin1)
        }
    }

    private enum PasteboardHTML {
        case none
        case html(String)
        case tooLarge
    }

    private static func pasteboardHTML(_ pasteboard: UIPasteboard) -> PasteboardHTML {
        guard pasteboard.types.contains(TableClipboard.htmlType) else { return .none }
        if let data = pasteboard.data(forPasteboardType: TableClipboard.htmlType) {
            guard data.count <= TableClipboard.maxHTMLBytes else { return .tooLarge }
            guard let string = String(data: data, encoding: .utf8) else { return .none }
            return .html(string)
        }
        if let string = pasteboard.value(forPasteboardType: TableClipboard.htmlType) as? String {
            guard string.utf8.count <= TableClipboard.maxHTMLBytes else { return .tooLarge }
            return .html(string)
        }
        return .none
    }

    @discardableResult
    func handleMediaDrop(
        _ providers: [(provider: NSItemProvider, kind: NativeMediaDropPaste.PayloadKind)],
        target: MediaDropTarget
    ) -> Bool {
        guard canFormat, tableMove == nil, tableKey == nil, mediaUploads?.canStartAnyUpload == true, !providers.isEmpty
        else { return false }
        guard providers.count <= NativeMediaDropPaste.maxItemsPerOperation else {
            noticeKey = .native_editor_media_drop_limit
            return false
        }
        guard !isBusy else {
            noticeKey = .native_editor_input_busy
            return false
        }
        guard session != nil, mediaUploads != nil,
            providers.allSatisfy({ $0.kind.node != nil }),
            surface.rangeIndex.entry(for: target.blockID) != nil
        else {
            noticeKey = .native_editor_input_unavailable
            return false
        }
        onMediaDropActivate?()
        return startMediaTransfer(providers: providers, targetBlockID: target.blockID, placement: target.placement)
    }

    @discardableResult
    private func pasteMedia(
        _ providers: [(provider: NSItemProvider, kind: NativeMediaDropPaste.PayloadKind)]
    ) -> Bool {
        guard canFormat, tableMove == nil, tableKey == nil, !providers.isEmpty else { return false }
        guard providers.count <= NativeMediaDropPaste.maxItemsPerOperation else {
            noticeKey = .native_editor_media_drop_limit
            return false
        }
        guard mediaUploads?.canStartAnyUpload == true else {
            noticeKey = .native_editor_media_upload_offline
            return false
        }
        guard !isBusy else {
            noticeKey = .native_editor_input_busy
            return false
        }
        guard let target = mediaInsertionTarget() else {
            noticeKey = .native_editor_paste_unavailable
            return false
        }
        return startMediaTransfer(providers: providers, targetBlockID: target.blockID, placement: target.placement)
    }

    /// Where pasted or attached media goes: in place of the caret's empty root paragraph, otherwise
    /// after the root block the caret or the selection's end is in.
    private func mediaInsertionTarget() -> (blockID: String, placement: MediaInsertPlacement)? {
        guard let view else { return nil }
        let entries = surface.rangeIndex.entries
        let blocks = surface.blocks
        guard !entries.isEmpty, entries.count == blocks.count else { return nil }

        let anchorUTF16 = NSMaxRange(view.selectedRange)
        let position =
            surface.rangeIndex.textPosition(atUTF16: anchorUTF16, isUpperBound: view.selectedRange.length > 0)?.position
            ?? (entries.count - 1)
        guard let rootRange = NativeMediaDropPaste.rootBlockRange(at: position, in: blocks) else { return nil }

        let rootBlock = blocks[rootRange.lowerBound]
        let isEmptySelectedRoot =
            view.selectedRange.length == 0
            && rootRange.lowerBound == position
            && NativeMediaDropPaste.isEmptyRootParagraph(range: rootRange, in: blocks)
        return (rootBlock.id, isEmptySelectedRoot ? .replaceOrAfter : .after)
    }

    @discardableResult
    private func startMediaTransfer(
        providers: [(provider: NSItemProvider, kind: NativeMediaDropPaste.PayloadKind)],
        targetBlockID: String,
        placement: MediaInsertPlacement
    ) -> Bool {
        guard canAcceptMediaDrop, let session, let mediaUploads else { return false }
        let nodes = providers.compactMap { $0.kind.node }
        guard nodes.count == providers.count, !nodes.isEmpty else { return false }

        // Synchronously initiate `NSItemProvider` staging so UIKit cross-app
        // security-scoped file representations stay valid across async awaits.
        let stagedBatch = NativeMediaDropPaste.stage(providers: providers)

        let posted = insertMediaBatch(nodes: nodes, at: targetBlockID, placement: placement) {
            [weak session, weak mediaUploads] insertedIDs in
            guard !insertedIDs.isEmpty, let session, !session.isClosed, let mediaUploads else {
                stagedBatch.cleanupAll()
                return
            }
            Task { @MainActor [weak session, weak mediaUploads] in
                let stagedItems = await stagedBatch.waitAll()
                guard let session, !session.isClosed, let mediaUploads else {
                    stagedBatch.cleanupAll()
                    return
                }
                var uploadTasks: [Task<Void, Never>] = []
                for (blockID, item) in zip(insertedIDs, stagedItems) {
                    if let task = mediaUploads.start(
                        item.source,
                        into: blockID,
                        slot: MediaBlock.Slot(node: item.node, url: ""),
                        in: session,
                        onCleanup: { item.cleanupStagingFile() })
                    {
                        uploadTasks.append(task)
                    } else {
                        item.cleanupStagingFile()
                    }
                }
                for task in uploadTasks {
                    await task.value
                }
                stagedBatch.cleanupAll()
            }
        }
        if !posted {
            if !isFrozen, noticeKey == nil { noticeKey = .native_editor_input_unavailable }
            stagedBatch.cleanupAll()
        }
        return posted
    }

    /// The payload is untrusted: the engine decodes, bounds and validates it
    /// and mints its ids; a too-large refusal (`.payloadTooLarge`) gets its own
    /// notice.
    private func pasteBlocks(_ payload: Data) -> Bool {
        directInsertion = nil
        guard let view, !compositionOwnsView, !isFrozen, !isDetached else { return false }
        guard !hasActiveBarrier else {
            noticeKey = .native_editor_input_busy
            return false
        }
        let index = surface.rangeIndex
        guard let entry = index.entry(atUTF16: view.selectedRange.location) ?? index.entries.last else {
            noticeKey = .native_editor_paste_unavailable
            return false
        }
        return applyStructural(
            entry.blockID, .insertSubtrees(payload: payload), refusal: .native_editor_paste_unavailable,
            retry: again { [weak self] in self?.pasteBlocks(payload) ?? false }, readsSelection: true)
    }

    /// Context-aware block paste replacing `range` in one undoable transaction
    /// (slice merge in prose, inline runs + hard breaks in a table cell, plain
    /// text in a code block).
    private func pasteBlocks(_ payload: Data, replacing range: NSRange) -> Bool {
        directInsertion = nil
        guard view != nil, !compositionOwnsView, !isFrozen, !isDetached else { return false }
        guard !hasActiveBarrier else {
            noticeKey = .native_editor_input_busy
            return false
        }
        let index = surface.rangeIndex
        guard let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: range.length > 0)
        else {
            noticeKey = .native_editor_paste_unavailable
            return false
        }
        guard !touchesFoldedContent(start.position, end.position) else {
            noticeKey = .native_editor_range_unavailable
            return false
        }
        let startBlockID = index.entries[start.position].blockID
        let pasteRange = NativePasteRange(
            startOffset: start.offset, endBlockID: index.entries[end.position].blockID, endOffset: end.offset)
        return applyStructural(
            startBlockID, .insertSubtrees(payload: payload, replacing: pasteRange),
            refusal: .native_editor_paste_unavailable,
            retry: again(at: range) { [weak self] in self?.pasteBlocks(payload, replacing: $0) ?? false })
    }

    private func pasteInline(_ payload: Data, replacing range: NSRange) -> Bool {
        directInsertion = nil
        guard view != nil, !compositionOwnsView, !isFrozen, !isDetached else { return false }
        guard !hasActiveBarrier else {
            noticeKey = .native_editor_input_busy
            return false
        }
        let index = surface.rangeIndex
        guard let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: range.length > 0)
        else {
            noticeKey = .native_editor_paste_unavailable
            return false
        }
        guard !touchesFoldedContent(start.position, end.position) else {
            noticeKey = .native_editor_range_unavailable
            return false
        }
        let startBlockID = index.entries[start.position].blockID
        let command = NativeRangeCommand(
            startOffset: start.offset, endBlockID: index.entries[end.position].blockID, endOffset: end.offset,
            replacement: "", newBlockIDs: [])
        return applyStructural(
            startBlockID, .pasteInline(payload: payload, range: command),
            refusal: .native_editor_paste_unavailable,
            retry: again(at: range) { [weak self] in self?.pasteInline(payload, replacing: $0) ?? false })
    }

    private enum PendingCopyKind {
        case none
        case subtree
        case inline
    }

    /// Writes `text` (and, for whole blocks or inline slices, their lossless
    /// payload, which the session encodes) once the payload arrives and, for a
    /// cut, once its delete was applied. `requiresPayload` (Copy block) writes
    /// nothing without one.
    @discardableResult
    private func copy(
        text: String?, blocks: [String]? = nil, inlineSlices: [ReplicaInlineSlice]? = nil,
        requiresPayload: Bool = false
    ) -> UUID {
        let id = UUID()
        let kind: PendingCopyKind =
            if blocks != nil { .subtree } else if inlineSlices != nil { .inline } else { .none }
        pendingCopies[id] = PendingCopy(
            text: text, kind: kind, requiresPayload: requiresPayload, payload: kind == .none ? .some(nil) : nil,
            after: nil)
        switch kind {
        case .subtree:
            if let blocks, !post(.copyPayload(surfaceID: surfaceID, requestID: id, blockIDs: blocks)) {
                pendingCopies[id] = nil
            }
        case .inline:
            if let inlineSlices,
                !post(.copyInlinePayload(surfaceID: surfaceID, requestID: id, slices: inlineSlices))
            {
                pendingCopies[id] = nil
            }
        case .none:
            break
        }
        return id
    }

    private struct PendingCopy {
        let text: String?
        let kind: PendingCopyKind
        let requiresPayload: Bool
        /// Nil until the session answered.
        var payload: Data??
        /// A cut's delete: written only once it was applied.
        var after: UUID?
    }

    private func flushCopies() {
        for (id, copy) in pendingCopies where copy.after == nil {
            guard let payload = copy.payload else { continue }
            pendingCopies[id] = nil
            if copy.requiresPayload, payload == nil {
                // Copy block without a lossless payload copies nothing.
                lastOutcome = false
                continue
            }
            writePasteboard(text: copy.text, payload: payload, kind: copy.kind)
        }
    }

    /// A command's result releases (or, refused, drops) the copies waiting for it.
    private func settleCopies(after command: UUID, applied: Bool) {
        for (id, copy) in pendingCopies where copy.after == command {
            if applied { pendingCopies[id]?.after = nil } else { pendingCopies[id] = nil }
        }
        flushCopies()
    }

    /// One pasteboard item: plain text and, when there is one, the lossless
    /// payload. Replaces whatever was there, as `string` did.
    private func writePasteboard(text: String?, payload: Data?, kind: PendingCopyKind) {
        var item: [String: Any] = [:]
        if let text { item[UTType.utf8PlainText.identifier] = text }
        if let payload {
            switch kind {
            case .subtree: item[BlockNoteSubtreePayload.pasteboardType] = payload
            case .inline: item[BlockNoteInlinePayload.pasteboardType] = payload
            case .none: break
            }
        }
        guard !item.isEmpty else { return }
        pasteboard.setItems([item])
    }

    // MARK: - Block actions (PR06d)

    /// The block the menu acts on: the caret's, or the one a selection lies
    /// in. Nil across blocks, while composing, in folded content or when
    /// editing stopped.
    func blockActionTarget() -> String? {
        guard let view, view.isEditable, !compositionOwnsView, !isFrozen, !isDetached else { return nil }
        let range = view.selectedRange
        let index = surface.rangeIndex
        guard
            let entry = index.entry(atUTF16: range.location)
                ?? (range.location == index.length ? index.entries.last : nil),
            NSMaxRange(range) <= NSMaxRange(entry.range), !surface.isHidden(blockID: entry.blockID)
        else { return nil }
        return entry.blockID
    }

    /// The block menu's Options row: the target block when it is a media block
    /// (its inspector opens through `requestedMedia`).
    func mediaOptionsTarget() -> String? {
        guard let id = blockActionTarget(), let position = surface.rangeIndex.position(for: id),
            surface.blocks.indices.contains(position), MediaBlock.isMediaLike(surface.blocks[position].node)
        else { return nil }
        return id
    }

    /// What `performBlockAction` would apply now (the engine's own
    /// validation, nothing written); the menu disables the rest.
    /// The session answers asynchronously (PR08b): until its answer for this
    /// block and structure is in, nothing is offered, and the answer refreshes
    /// the menu (`availability` is observed).
    func availableBlockActions() -> [NativeBlockAction] {
        guard let id = blockActionTarget() else { return [] }
        if let cached = availability[id], cached.revision == structureRevision { return cached.actions }
        requestAvailability(id)
        return []
    }

    private func requestAvailability(_ id: String) {
        guard !requestedAvailability.contains(id) else { return }
        requestedAvailability.insert(id)
        let candidates = NativeBlockAction.allCases.map {
            ReplicaAvailabilityCandidate(action: $0, kind: blockKind($0, id))
        }
        _ = post(.requestAvailability(surfaceID: surfaceID, blockID: id, candidates: candidates))
    }

    /// One durable command on the target block and its subtree (Copy writes
    /// only the pasteboard). A move or duplicate keeps the selection at the
    /// same offsets in its block wherever that lands; delete and insert place
    /// the engine's caret. Unavailable actions are quiet no-ops.
    @discardableResult
    func performBlockAction(_ action: NativeBlockAction) -> Bool {
        directInsertion = nil
        guard let view, let id = blockActionTarget(), let entry = surface.rangeIndex.entry(for: id) else {
            return false
        }
        if action == .copy { return copyBlock(id) }
        guard let kind = blockKind(action, id) else { return false }
        let range = view.selectedRange
        // The menu's target, never Tab's caret rules: whatever the menu offered
        // (a caret at the document end, a selection with its separator) applies.
        // Indent and outdent leave every block where it was in storage.
        let retry = again { [weak self] in self?.performBlockAction(action) ?? false }
        if action == .indent || action == .outdent {
            return applyStructural(id, kind, refusal: nil, keeping: range, retry: retry, readsSelection: true)
        }
        let keeps = [.moveUp, .moveDown, .duplicate].contains(action)
        // A move is silent on screen: VoiceOver says the move's own name once it applied, and
        // says nothing when the engine refused it.
        let announced: String? = action == .moveUp || action == .moveDown ? blockActionLabel(action) : nil
        return applyStructural(
            id, kind, refusal: nil,
            remapping: keeps ? (id, range.location - entry.textRange.location, range.length) : nil, retry: retry,
            readsSelection: true,
            onSettled: { [weak self] applied in
                guard applied, let announced else { return }
                self?.postAnnouncement(announced)
            })
    }

    private func blockActionLabel(_ action: NativeBlockAction) -> String {
        let labels = view?.blockControls.labels ?? NativeEditorLabels()
        return labels.blockActions[action] ?? action.rawValue
    }

    private func blockKind(_ action: NativeBlockAction, _ id: String) -> NativeEditCommand.Kind? {
        switch action {
        case .moveUp: .moveUp
        case .moveDown: .moveDown
        case .indent: .indent
        case .outdent: .outdent
        case .insertAbove: .insertBlock(newID: UUID().uuidString, before: true)
        case .insertBelow: .insertBlock(newID: UUID().uuidString, before: false)
        case .duplicate: .duplicate(newIDs: subtree(id).map { _ in UUID().uuidString })
        case .delete: .deleteBlock
        case .copy: nil
        }
    }

    /// The block's preorder positions with its descendants, folded ones included.
    private func subtree(_ id: String) -> Range<Int> {
        guard let start = surface.rangeIndex.position(for: id) else { return 0..<0 }
        var end = start + 1
        while end < surface.blocks.count, surface.blocks[end].depth > surface.blocks[start].depth { end += 1 }
        return start..<end
    }

    /// Copy block: the subtree's lossless payload and its visible plain text,
    /// written when the session has encoded it (nothing without one).
    private func copyBlock(_ id: String) -> Bool {
        let span = subtree(id)
        guard let first = surface.rangeIndex.entry(for: id),
            let last = surface.rangeIndex.entries.indices.contains(span.upperBound - 1)
                ? surface.rangeIndex.entries[span.upperBound - 1] : nil
        else { return false }
        let range = NSRange(location: first.range.location, length: NSMaxRange(last.textRange) - first.range.location)
        copy(
            text: NativeClipboard.plainText(for: range, surface: surface, serverOrigin: serverOrigin), blocks: [id],
            requiresPayload: true)
        return true
    }

    /// The edit menu's Block submenu, unavailable actions disabled.
    func blockMenuActions() -> [UIAction] {
        let labels = view?.blockControls.labels ?? NativeEditorLabels()
        let available = Set(availableBlockActions())
        guard !available.isEmpty else { return [] }
        return NativeBlockAction.allCases.map { action in
            UIAction(
                title: labels.blockActions[action] ?? action.rawValue,
                attributes: !available.contains(action) ? .disabled : action == .delete ? .destructive : []
            ) { [weak self] _ in self?.performBlockAction(action) }
        }
    }

    /// VoiceOver's custom actions on the text view: the available block actions.
    func blockAccessibilityActions(only allowed: Set<NativeBlockAction>? = nil) -> [UIAccessibilityCustomAction] {
        let labels = view?.blockControls.labels ?? NativeEditorLabels()
        return availableBlockActions()
            .filter { allowed?.contains($0) ?? true }
            .map { action in
                UIAccessibilityCustomAction(name: labels.blockActions[action] ?? action.rawValue) { [weak self] _ in
                    self?.performBlockAction(action) ?? false
                }
            }
    }

    /// The long-press edit menu adds Paste and Match Style beside Paste (UIKit
    /// omits it while `allowsEditingTextAttributes` is false) and a Block
    /// submenu for the target block.
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement])
        -> UIMenu?
    {
        var children = suggestedActions
        var changed = false
        let pastePlainAction = #selector(UIResponderStandardEditActions.pasteAndMatchStyle(_:))
        if canPastePlainTextFromPasteboard(), !Self.menuContains(children, action: pastePlainAction) {
            let title = view?.blockControls.labels.pasteAndMatchStyle ?? NativeEditorLabels().pasteAndMatchStyle
            let command = UICommand(title: title, action: pastePlainAction)
            if let updated = Self.inserting(
                command, after: #selector(UIResponderStandardEditActions.paste(_:)), in: children)
            {
                children = updated
            } else {
                children.append(command)
            }
            changed = true
        }
        let actions = blockMenuActions()
        if !actions.isEmpty {
            let title = view?.blockControls.labels.blockMenu ?? NativeEditorLabels().blockMenu
            children.append(UIMenu(title: title, children: actions))
            changed = true
        }
        return changed ? UIMenu(children: children) : nil
    }

    private static func menuContains(_ elements: [UIMenuElement], action: Selector) -> Bool {
        for element in elements {
            if let command = element as? UICommand, command.action == action { return true }
            if let menu = element as? UIMenu, menuContains(menu.children, action: action) { return true }
        }
        return false
    }

    private static func inserting(_ item: UIMenuElement, after action: Selector, in elements: [UIMenuElement])
        -> [UIMenuElement]?
    {
        for (index, element) in elements.enumerated() {
            if let command = element as? UICommand, command.action == action {
                var copy = elements
                copy.insert(item, at: index + 1)
                return copy
            }
            if let menu = element as? UIMenu, let updated = inserting(item, after: action, in: menu.children) {
                var copy = elements
                copy[index] = menu.replacingChildren(updated)
                return copy
            }
        }
        return nil
    }

    private static func isNewline(_ text: String) -> Bool {
        text == "\n" || text == "\r"
    }

    /// The end-of-document boundary has no owner, so it is never a block start.
    func isBlockStart(_ location: Int) -> Bool {
        surface.rangeIndex.entry(atUTF16: location)?.range.location == location
    }

    // MARK: - Marked text

    /// Called by `setMarkedText` before UIKit applies the marked range.
    func beginComposition(markedText: String) -> Bool {
        guard let view, view.isEditable, !isFrozen, !isDetached else { return false }
        if surface.blocks.isEmpty, barrier?.isSeed == true || pendingSeed { return false }
        directInsertion = nil
        let began = composition.begin(markedText: markedText)
        if began {
            noticeKey = nil
            activeInlineTrigger = nil
            view.blockDragController?.cancelDrag()
            view.blockDragController?.updateHandle()
        }
        return began
    }

    /// `text` is UIKit's committed string; nil commits the last marked string.
    /// An orphaned commit becomes a pending recovery entry, shown by the view.
    /// A barrier: the result reconciles the display (one undo step, grouped
    /// by the session).
    @discardableResult
    func commitComposition(text: String? = nil) -> Bool {
        guard composition.isActive else { return false }
        typingCaret = nil
        let replaced = composition.target
        guard let commit = composition.commit(text: text) else {
            releaseCancelled(replaced)
            return true
        }
        surface.holdForComposition(false)
        var commitText = sourceKind == nil ? commit.text : NativeClipboard.normalizingLineBreaks(commit.text)
        if sourceKind == .inlineMath {
            commitText = commitText.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        }
        if let sourceKind {
            let currentLength =
                surface.rangeIndex.entry(for: commit.blockID)?.textRange.length ?? commit.range.upperBound
            let limit = sourceKind.maxUTF16
            let validCharacters = SourceBlock.isValidReplacement(commitText, node: sourceKind.nodeName)
            let remainingLength = max(0, currentLength - commit.range.count)
            let withinLimit =
                commitText.utf16.count <= limit && remainingLength <= limit - commitText.utf16.count
            guard validCharacters, withinLimit else {
                composition.finish(commit.id)
                composition.recover(commitText, blockID: commit.blockID)
                _ = post(.compositionCancel(surfaceID: surfaceID))
                if let entry = surface.rangeIndex.entry(for: commit.blockID) {
                    selection.place(
                        NSRange(
                            location: entry.textRange.location + min(commit.range.lowerBound, entry.textRange.length),
                            length: 0))
                }
                noticeKey = withinLimit ? .native_editor_input_unavailable : .native_editor_paste_too_large
                releaseComposition()
                return false
            }
        }
        guard !isBusy, intents.isEmpty else {
            // Behind held input the commit is held like a key, in order (the
            // session's composition is cancelled); a full queue keeps it as recovery.
            composition.finish(commit.id)
            // Held text replaces the selection then current. Behind a cancel that is the word it left
            // selected, which this composition stood over.
            if unansweredCancels > 0 { select(commit.range, in: commit.blockID) }
            _ = post(.compositionCancel(surfaceID: surfaceID))
            if intents.count < Self.maxIntents {
                hold(.insert(commitText))
            } else {
                composition.recover(commitText, blockID: commit.blockID)
            }
            releaseComposition()
            return true
        }
        // Shown at once and journaled in order, unless the block holds inline
        // objects: there the commit stays unpredicted and reconciles cleanly
        // when `.composition(.committed)` arrives.
        if let entry = surface.rangeIndex.entry(for: commit.blockID),
            let position = surface.rangeIndex.position(for: commit.blockID)
        {
            if surface.blocks[position].hasInlineObjects {
                pendingCompositionCommit = (id: commit.id, blockID: commit.blockID, text: commitText)
                selection.place(
                    NSRange(location: entry.textRange.location + commit.range.lowerBound, length: 0))
            } else {
                let runs = surface.blocks[position].runs
                let caret = NSRange(
                    location: entry.textRange.location + commit.range.lowerBound + commitText.utf16.count, length: 0)
                asOneKeyboardChange {
                    surface.predict(
                        NativeTextSurface.Prediction(
                            commandID: commit.id, blockID: commit.blockID, range: commit.range, text: commitText,
                            marks: NativeMarkSelection.inherited(runs, at: commit.range.lowerBound)))
                    selection.place(caret)
                }
                // While a barrier is in flight its retry maps through the commit,
                // and the commit's caret is the user's latest selection.
                if barrier != nil {
                    barrierShown.append(
                        Shown(
                            deltas: [(commit.blockID, [TextDelta(range: commit.range, replacement: commitText)])],
                            replaced: [], reset: false))
                    userSelection = blockSelection().map { ($0, barrierShown.count) }
                }
            }
        }
        lastCommandID = commit.id
        // A post that fails stops authoring; the rollback keeps the text.
        _ = post(.compositionCommit(surfaceID: surfaceID, epoch: epoch, commandID: commit.id, text: commitText))
        releaseComposition()
        // An IME committing a bare space is a typed space like any other; the
        // commit is posted first, so the conversion follows it in order.
        if commitText == " " { convertMarkdownShortcutIfNeeded() }
        return true
    }

    @discardableResult
    func cancelComposition() -> Bool {
        guard composition.isActive else { return false }
        let replaced = composition.target
        let cancelled = composition.cancel()
        // A cancel that could not be posted froze authoring: its notice stays.
        if cancelled, !isFrozen { noticeKey = nil }
        releaseCancelled(replaced)
        return cancelled
    }

    /// The text the marked text stood over is back, and selected again: macOS takes back a word
    /// completion this way and inserts the whole word over it.
    private func releaseCancelled(_ replaced: (blockID: String, range: Range<Int>)?) {
        surface.holdForComposition(false)
        if let replaced { select(replaced.range, in: replaced.blockID) }
        releaseComposition()
    }

    /// Not while a step or a commit is in flight: its own caret comes with its answer. Nor once frozen:
    /// the rollback dropped the predictions `range` was measured with.
    private func select(_ range: Range<Int>, in blockID: String) {
        guard barrier == nil, pendingCompositionCommit == nil, !isFrozen,
            let entry = surface.rangeIndex.entry(for: blockID)
        else { return }
        selection.place(NSRange(location: entry.textRange.location + range.lowerBound, length: range.count))
    }

    // MARK: - Undo (PR07b)

    /// Whether Undo applies now: there is a step, and editing is possible (not
    /// read-only, frozen or composing).
    /// The stacks are the session's, mirrored from each delivery; a typed key
    /// still waiting for its append is undoable already (the step follows it).
    var canUndo: Bool { canEdit && (history.canUndo || !surface.predictions.isEmpty) }
    var canRedo: Bool { canEdit && history.canRedo && surface.predictions.isEmpty }

    @discardableResult
    func undo() -> Bool { applyHistory(.undo) }

    @discardableResult
    func redo() -> Bool { applyHistory(.redo) }

    /// One durable history step through the engine: journaled before the
    /// surface sees it, saved and placed like any command, then the selection
    /// the step stored is shown. Undo and redo are boundaries on both sides.
    private func applyHistory(_ kind: NativeEditCommand.Kind) -> Bool {
        directInsertion = nil
        guard canEdit else { return false }
        return postBarrier(
            "", kind, refusal: nil, placement: .history, undoBefore: true, undoAfter: true,
            retry: again { [weak self] in self?.applyHistory(kind) ?? false })
    }

    /// The next typing starts a new undo step (the session already stopped
    /// capturing around the command).
    private func endUndoStep() {
        typingCaret = nil
    }

    /// A retry for a stale barrier: none while retrying, so it happens once.
    private var isRetrying = false

    /// A retry of an action on a document range captured when it was posted:
    /// the range is first moved through what the display showed since, so a
    /// peer edit before it does not shift the retry onto other text.
    private func again(at range: NSRange, _ action: @escaping (NSRange) -> Bool) -> (() -> Bool)? {
        guard !isRetrying, let anchors = blockRange(range) else { return nil }
        return again { [weak self] in
            guard let self, let mapped = self.mapThroughBarrier(anchors) else { return false }
            return action(mapped)
        }
    }

    private func again(_ action: @escaping () -> Bool) -> (() -> Bool)? {
        guard !isRetrying else { return nil }
        return { [weak self] in
            guard let self else { return false }
            self.isRetrying = true
            defer { self.isRetrying = false }
            return action()
        }
    }

    // MARK: - Recovery

    /// Inserts recovered text at the caret through the ordinary durable
    /// command path. A caret the command path refuses keeps the entry.
    @discardableResult
    func insertRecovery(_ recovery: ProvisionalRecovery) -> Bool {
        guard let view, !compositionOwnsView, replace(range: view.selectedRange, with: recovery.text) else {
            return false
        }
        composition.resolveRecovery(recovery)
        return true
    }

    func copyRecovery(_ recovery: ProvisionalRecovery) {
        pasteboard.string = recovery.text
        composition.resolveRecovery(recovery)
    }

    func discardRecovery(_ recovery: ProvisionalRecovery) {
        composition.resolveRecovery(recovery)
    }

    /// Authoring stops: predictions roll back into a recovery entry, held keys
    /// with them, and the view is read-only.
    func stopAfterStorageFailure() {
        // Under a composition the rollback's offsets are not storage's: it waits.
        guard !compositionOwnsView else {
            failsAfterComposition = true
            return
        }
        directInsertion = nil
        pendingSeed = false
        let first = !isFrozen
        isFrozen = true
        let dropped = barrier?.onSettled
        barrier = nil
        if !surface.predictions.isEmpty || !intents.isEmpty { rollBack() }
        // No delete will be applied and no payload may come: nothing is copied.
        pendingCopies = [:]
        view?.isEditable = false
        view?.resignFirstResponder()
        noticeKey = .native_editor_storage_failed
        if first { onFrozen() }
        dropped?(false)
    }

    /// A remote integrate brought in content this editor cannot author: the
    /// surface stops taking input, with the same reason an open of such a
    /// document shows. Nothing is rolled back — predictions and a composition
    /// commit already posted are journaled and still save — and text held
    /// behind a barrier, which was never posted, is kept as a recovery entry
    /// (a held backspace is dropped, as `rollBack` drops it).
    func stopForUnfamiliarContent() {
        // Under a composition the view is UIKit's: the stop waits for its end.
        guard !compositionOwnsView else {
            stopsForUnfamiliarContent = true
            return
        }
        guard !isFrozen else { return }
        isFrozen = true
        pendingSeed = false
        let dropped = barrier?.onSettled
        barrier = nil
        pendingCopies = [:]
        let droppedIntents = intents
        var held = ""
        for case .insert(let typed) in droppedIntents { held += typed }
        intents = []
        if !held.isEmpty, let block = blockSelection()?.start.0 ?? surface.blocks.first?.id {
            composition.recover(held, blockID: block)
        }
        view?.isEditable = false
        view?.resignFirstResponder()
        dropped?(false)
        settleDroppedMoveIntents(droppedIntents)
    }

    /// The session closed: nothing more is posted.
    func detach() {
        isDetached = true
        pendingSeed = false
        pendingInputStarts.removeAll(keepingCapacity: false)
        let dropped = barrier?.onSettled
        barrier = nil
        let droppedIntents = intents
        intents = []
        history.destroy()
        view?.blockDragController?.cancelDrag()
        view?.blockDragController?.updateHandle()
        dropped?(false)
        settleDroppedMoveIntents(droppedIntents)
    }

    /// A composition this editor cannot support (a multi-block selection, an
    /// opaque target): keep the preserved read-only refusal and never let
    /// provisional text become committed content.
    func refuseComposition() {
        directInsertion = nil
        if surface.blocks.isEmpty, barrier?.isSeed == true || pendingSeed {
            view?.unmarkText()
            return
        }
        // Folding is view state and never locks the editor: a composition that
        // would start in folded content is cancelled (nothing was marked or
        // written), the keyboard is told, and the caret moves out of the fold.
        if let view, surface.isHidden(atUTF16: view.selectedRange.location) {
            view.unmarkText()
            keepSelectionVisible()
            noticeKey = .native_editor_range_unavailable
            return
        }
        // A storage failure (a begin that could not be posted) keeps its notice.
        if !isFrozen { noticeKey = .native_editor_marked_unavailable }
        view?.isEditable = false
        view?.resignFirstResponder()
        onRefusedComposition?()
    }
}
