import Foundation

/// The headless document engine (B6a/B6b): the layer a native editor sits on.
///
/// **It borrows the replica; it never owns it.** The `YDoc` belongs to
/// `DocumentCollaborationManager` or a separate `NativeEditorSession` on the main actor (the one-owner rule), and
/// the engine only reads and writes it through the writer. When the owner
/// destroys the replica — a fail-safe, a suspend teardown — `YDoc.onDestroy`
/// fires and the engine detaches: its hooks are cleared, buffered patches are
/// dropped (even mid-delivery), and every later intent throws
/// `DocumentEngineError.detached`. Releasing the engine detaches it too. Nothing
/// here can touch a destroyed store.
///
/// **Buffering.** `YDoc.afterTransaction` runs inside the transaction's
/// observer phase, where a text delta is valid and the store is pre-gc/pre-merge.
/// The engine only *buffers* there. Delivery happens at `YDoc.afterAllTransactions`
/// — the outermost cleanup has finished, `doc.transaction` is nil, and a surface
/// that opens a transaction from `applyPatch` is queued and drained by the same
/// `transact` call, exactly as yjs does. A surface therefore never sees a patch
/// built from a half-cleaned store, and never runs mid-cleanup.
///
/// **Local intents emit patches too.** The engine does not suppress the patch
/// for the edit it just made: the same transaction may also carry a format
/// cleanup or a split's new block, and a surface that skipped it would drift.
/// A surface that already applied the keystroke itself reconciles; see
/// `EditorSurface`.
///
/// **Remote updates are the owner's.** The engine never applies a peer's
/// update: `DocumentCollaborationManager` owns the replica and calls
/// `doc.applyUpdate(_:origin: .remote)`. The engine observes the resulting
/// transaction like any other and patches the surface.
///
/// **Single consumer of the delivery hooks.** `afterAllTransactions` and
/// `onDestroy` are single-slot, so the engine asserts it is their only
/// consumer; `afterTransaction` is chained and restored on detach.
///
/// **Isolation (PR08a).** No actor annotation: the engine, like the replica it
/// borrows, is confined to whichever isolation domain creates it (today the
/// main actor; an actor in PR08b). It is not `Sendable` and never crosses
/// domains; only its value outputs (`BlockPatch`, `EditorSelection`, …) do.
final class DocumentEngine {
    private let doc: YDoc
    private let writer: BlockNoteWriter
    private var builder: PatchBuilder
    private enum SurfaceEvent {
        case patch(BlockPatch)
        case compositionEnded(UInt)
    }
    private var buffered: [SurfaceEvent] = []
    private var selection: RelativeEditorSelection?
    private var composition: CompositionQueue?
    private var isDeferringComposition = false
    /// Retained through pending rebuilds and chained relative restarts. Raw
    /// surface offsets stay locked until the final deferral-complete signal.
    private var deferredBlockIDs: Set<String> = []
    /// A reset freezes every block. Unlike the queue, this survives logical
    /// composition end and stays latched until final deferral completion.
    private var isWholeListDeferred = false
    private var compositionGeneration: UInt = 0
    private var isFlushing = false
    private let previousAfterTransaction: ((YTransaction) -> Void)?
    private(set) var isDetached = false
    /// True between `compositionBegan` and its commit/cancel. The surface stays
    /// frozen until the final deferral-complete signal.
    var isComposing: Bool { composition != nil }
    private(set) var revision: UInt64
    private var nativeCommand: NativeEditCommand?
    private var nativeEmission = 0
    private var holdingDurableRemote = false
    private(set) var nativeWriteFailed = false
    private(set) var nativeSnapshotCount = 0
    /// The update whose persistence failed, kept only for diagnostics and tests.
    /// Authoring and delivery are frozen (`nativeWriteFailed`); nothing retries,
    /// sends or journals it. Recovery reopens from the durable store instead.
    private(set) var unconfirmedNativeUpdate: Data?
    /// Installed by a durable replica owner: every revision must be a journal
    /// entry, so an unjournaled transaction freezes the engine (instead of
    /// drifting `revision` from `manifest.revision`) and then calls this.
    var onUnjournaledTransaction: (() -> Void)?
    /// The relative selection when the command now armed began (nil outside
    /// one): the native history stores it with the step it captures (PR07b).
    private(set) var selectionBeforeCommand: RelativeEditorSelection?
    /// Every transaction recorded while a history step runs; nil otherwise.
    private var stepTransactions: [YTransaction]?

    /// The surface patches are delivered to. Weak: the surface owns the engine,
    /// not the other way round. A patch delivered while it is `nil` is lost and
    /// there is no catch-up, so attach the surface before the first transaction
    /// and keep it for the engine's lifetime.
    weak var surface: EditorSurface?

    /// Blocks projected into snapshots since the engine was created — the
    /// O(touched blocks) test seam.
    var projectedBlockCount: Int { builder.projectedBlocks }
    /// Changed types classified since the engine was created.
    var visitedTypeCount: Int { builder.visitedTypes }
    /// Index entries visited while emitting since the engine was created — the
    /// O(touched) emit-loop seam.
    var visitedEntryCount: Int { builder.visitedEntries }

    /// A settled per-block projection through the same canonical identity
    /// index used for writing. Native echoes must not scan all container IDs.
    func nativeSnapshot(for blockID: String) -> BlockSnapshot? {
        guard !isDetached, !nativeWriteFailed, builder.index.isCanonical,
            let entry = builder.index.entries[blockID]
        else { return nil }
        nativeSnapshotCount += 1
        return BlockSnapshot(builder.nativeSnapshot(entry))
    }

    /// The tree projection of one indexed block, with its handle. Nil when
    /// the index is not canonical or does not hold the id.
    func nativeBlock(_ blockID: String) -> NativeBlockSnapshot? {
        guard !isDetached, builder.index.isCanonical, let entry = builder.index.entries[blockID] else { return nil }
        return builder.nativeSnapshot(entry)
    }

    init(doc: YDoc, surface: EditorSurface? = nil, revision: UInt64 = 0) {
        self.doc = doc
        self.revision = revision
        self.surface = surface
        self.writer = BlockNoteWriter(doc: doc, schemas: BlockNoteWriter.nativePropSchemas)
        self.builder = PatchBuilder(doc: doc)
        assert(
            doc.afterAllTransactions == nil && doc.onDestroy == nil,
            "DocumentEngine is the single consumer of afterAllTransactions/onDestroy")
        self.previousAfterTransaction = doc.afterTransaction
        let previous = doc.afterTransaction
        doc.afterTransaction = { [weak self] transaction in
            previous?(transaction)
            self?.record(transaction)
        }
        doc.afterAllTransactions = { [weak self] in self?.flush() }
        doc.onDestroy = { [weak self] in self?.detach() }
    }

    // MARK: - Intents (UI → model)

    // Input offsets are replica coordinates. Deferred blocks reject local
    // input with .composingBlock through final rebuild/completion delivery.

    /// UIKit delegates refuse their default mutation and use this command path.
    /// Buffer echoes until the incremental bytes are durable, then reconcile
    /// exactly once into canonical storage. There is no provisional UIKit edit.
    @discardableResult
    func replaceText(_ command: NativeEditCommand, persist: (Data) throws -> Void) throws -> Data {
        try requireCompositionBoundary()
        try requireEditableBlock(command.blockID)
        guard nativeCommand == nil, !holdingDurableRemote, !isFlushing, composition == nil,
            revision == command.baseRevision, revision < UInt64.max
        else { throw DocumentEngineError.staleNativeCommand }
        guard case .replace(let range, let replacement, let marks) = command.kind else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        // An empty text-capable element has no XmlText yet; the writer creates
        // one on the first insertion. An element with inline nodes is not empty
        // and stays refused.
        guard builder.index.isCanonical, let entry = builder.index.entries[command.blockID],
            entry.isProjectable,
            !builder.nativeSnapshot(entry).block.fidelity.isOpaque,
            entry.isSimpleContainer, let element = entry.element,
            case .xmlElement(let node)? = element.typeRef,
            writer.schemas[node] != nil || isCellText(entry) || isSourceText(entry),
            // A cell paragraph may hold hard breaks or inline objects, and prose
            // blocks may hold familiar inline objects (PR13c).
            entry.isSimpleText || entry.hasInlineObjects || element.length == 0 || isCellText(entry)
                || isSourceText(entry),
            // Code and source blocks keep "\n" as a source line break; in prose
            // or inline math a newline is forbidden/a block break. Source buffers
            // also reject control characters other than `\n` and `\t`.
            isSourceText(entry)
                ? true
                : !replacement.unicodeScalars.contains(where: {
                    $0.value == 0xfffc || (CharacterSet.newlines.contains($0) && !(node == "codeBlock" && $0 == "\n"))
                }),
            !isSourceText(entry) || (marks?.isEmpty != false),
            marks?.allSatisfy({ Self.isMarkValue($0) && $0.valueJSON != "null" }) != false
        else { throw DocumentEngineError.unsupportedNativeInput }
        let isSource = isSourceText(entry)
        let target = isSource ? nil : try textTarget(entry)
        if isSource {
            try validateSourceReplacement(entry, node: node, range: range, with: replacement, marks: marks)
        } else {
            let units = textUnits(entry)
            guard !entry.isSimpleText || entry.textType?.length == UInt(units.count),
                entry.isSimpleText || entry.hasInlineObjects || element.length == 0 || isCellText(entry)
                    || units.isEmpty,
                Self.validSurrogateBoundaries(units, range: range)
            else { throw DocumentEngineError.unsupportedNativeInput }
        }
        nativeCommand = command
        nativeEmission = 0
        selectionBeforeCommand = selection
        defer { selectionBeforeCommand = nil }
        do {
            let update: Data
            if isSource {
                update = try writer.replaceSourceText(
                    in: element, range: range, with: replacement,
                    block: SourceTarget.ownerID(of: entry.id) ?? entry.id)
            } else {
                update = try writer.replaceText(
                    in: target!, range: range,
                    with: replacement,
                    marks: marks.map { YTextAttributes($0.map { ($0.key, $0.valueJSON) }) })
            }
            unconfirmedNativeUpdate = update
            try persist(update)
            revision += 1
            unconfirmedNativeUpdate = nil
            nativeCommand = nil
            flush()
            return update
        } catch {
            // Transactions have no rollback. Stop *all* authoring and delivery
            // rather than retry against a graph whose bytes were not confirmed.
            nativeCommand = nil
            nativeWriteFailed = true
            buffered = []
            throw error
        }
    }

    /// One durable structural command: Return, boundary Backspace or a range
    /// replacement (`.range`: typing, deleting, pasting or dictating over a
    /// selection that may span blocks, newlines splitting blocks). The same
    /// journal-before-publication barrier as `replaceText`: the writer's
    /// incremental bytes are persisted before the surface sees the patch, and
    /// the command's own echo is stamped so the surface reconciles once (and
    /// the durable owner's unjournaled-transaction guard does not fire).
    ///
    /// The keyboard-level choices follow BlockNote 0.56 before its block
    /// commands run (see `BlockNoteWriter`): Return on an empty list item
    /// resets it to a paragraph in place; Backspace at the start of a heading
    /// or list item resets it to a paragraph; only a paragraph joins the block
    /// above. Tree rules (PR06a): Return in an empty nested block outdents it,
    /// Backspace at a nested paragraph's start merges into the block above (a
    /// first child into its parent) and outdents only when it cannot, and `.indent`/
    /// `.outdent` are `sinkListItem`/`liftListItem`. Every refusal is validated
    /// before `nativeCommand` is set, so an unsupported shape (opaque,
    /// placeholder, inline nodes, a child that cannot move, code, the first
    /// block, such a block anywhere in a range) throws
    /// `.unsupportedNativeInput` and never freezes the engine. Returns the
    /// caret the surface should place.
    @discardableResult
    func applyStructural(
        _ command: NativeEditCommand, persist: (Data) throws -> Void
    ) throws -> EditorPosition {
        let (write, caret) = try prepareStructural(command)
        nativeCommand = command
        nativeEmission = 0
        selectionBeforeCommand = selection
        defer { selectionBeforeCommand = nil }
        do {
            let update = try write()
            let position = caret()
            unconfirmedNativeUpdate = update
            try persist(update)
            revision += 1
            unconfirmedNativeUpdate = nil
            nativeCommand = nil
            flush()
            return position
        } catch {
            nativeCommand = nil
            // The writer validates before its transaction, and every transaction
            // stamps an emission: a writer refusal with none wrote nothing (for
            // example a malformed or duplicate id elsewhere that `find` walks).
            if nativeEmission == 0, error is BlockNoteWriter.Error {
                throw DocumentEngineError.unsupportedNativeInput
            }
            // Transactions have no rollback. Stop all authoring and delivery
            // rather than retry against a graph whose bytes were not confirmed.
            nativeWriteFailed = true
            buffered = []
            throw error
        }
    }

    /// Seeds an empty canonical document with one empty paragraph `newID`,
    /// journaled before publication. Re-checks emptiness against the live
    /// replica: if blocks already exist (e.g. from a concurrent remote update),
    /// returns `nil` without mutating, persisting, or advancing `revision`.
    /// Uses an untracked (`origin: nil`) transaction so implicit empty-document
    /// scaffolding is not an undo step.
    @discardableResult
    func seedEmptyParagraph(
        _ command: NativeEditCommand, persist: (Data) throws -> Void
    ) throws -> EditorPosition? {
        try requireCompositionBoundary()
        guard nativeCommand == nil, !holdingDurableRemote, !isFlushing, composition == nil,
            revision == command.baseRevision, revision < UInt64.max
        else { throw DocumentEngineError.staleNativeCommand }
        guard case .seedEmptyParagraph(let newID) = command.kind, !newID.isEmpty,
            !NativeBlockProjection.hasUnsupportedAuxiliaryRoot(doc),
            builder.index.isCanonical
        else { throw DocumentEngineError.unsupportedNativeInput }
        if !builder.index.order.isEmpty {
            return nil
        }
        if let root = doc.share[BlockNoteYjs.fragmentField] {
            let rootChildren = YBlockProjection.children(of: root, includeFormats: false)
            if !rootChildren.isEmpty {
                guard rootChildren.count == 1,
                    case .type(let group) = rootChildren[0].content,
                    group.typeRef == .xmlElement(nodeName: "blockGroup")
                else { throw DocumentEngineError.unsupportedNativeInput }
                if !YBlockProjection.children(of: group, includeFormats: false).isEmpty {
                    return nil
                }
            }
        }
        nativeCommand = command
        nativeEmission = 0
        selectionBeforeCommand = selection
        defer { selectionBeforeCommand = nil }
        do {
            guard let update = try writer.seedEmptyParagraph(id: newID) else {
                nativeCommand = nil
                return nil
            }
            unconfirmedNativeUpdate = update
            try persist(update)
            revision += 1
            unconfirmedNativeUpdate = nil
            nativeCommand = nil
            flush()
            return EditorPosition(blockID: newID, offset: 0, assoc: -1)
        } catch {
            nativeCommand = nil
            if error is BlockNoteWriter.Error, buffered.isEmpty {
                throw DocumentEngineError.unsupportedNativeInput
            }
            nativeWriteFailed = true
            buffered = []
            throw error
        }
    }

    /// One durable step of the native history (PR07b: `.undo`/`.redo`). `step`
    /// runs the step's own transaction, whose origin is neither `.localUser` nor
    /// `.remote` (so its patch is `.other`, which every surface applies), and
    /// returns whether anything changed. The same journal-before-publication
    /// barrier as `applyStructural`: the step's incremental bytes are persisted
    /// before the surface sees its patch, and the armed command keeps the durable
    /// owner's unjournaled-transaction guard quiet. Refused before `step` runs
    /// while composing or until a composition's rebuild is delivered, after a
    /// failed write, or with a stale revision. Returns false when nothing changed
    /// (nothing is journaled then).
    @discardableResult
    func applyHistoryStep(
        _ command: NativeEditCommand, step: () throws -> Bool, persist: (Data) throws -> Void
    ) throws -> Bool {
        try requireCompositionBoundary()
        guard composition == nil, !isDeferringComposition, deferredBlockIDs.isEmpty, !isWholeListDeferred else {
            throw DocumentEngineError.composingBlock
        }
        guard !isFlushing, revision == command.baseRevision, revision < UInt64.max else {
            throw DocumentEngineError.staleNativeCommand
        }
        guard command.kind == .undo || command.kind == .redo else { throw DocumentEngineError.unsupportedNativeInput }
        nativeCommand = command
        nativeEmission = 0
        selectionBeforeCommand = selection
        stepTransactions = []
        defer {
            selectionBeforeCommand = nil
            stepTransactions = nil
        }
        do {
            let changed = try step()
            let updates = try (stepTransactions ?? []).compactMap { try YTransactionEncoder.encodeUpdate($0) }
            // One step is one transaction, and a change always has bytes:
            // anything else cannot be journaled as one entry.
            guard updates.count <= 1, changed == !updates.isEmpty else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            if let update = updates.first {
                unconfirmedNativeUpdate = update
                try persist(update)
                revision += 1
                unconfirmedNativeUpdate = nil
            }
            nativeCommand = nil
            flush()
            return changed
        } catch {
            // The step's transaction may have run: no rollback, so freeze as a
            // failed append does rather than retry against an unconfirmed graph.
            nativeCommand = nil
            nativeWriteFailed = true
            buffered = []
            throw error
        }
    }

    /// Replaces the relative selection with one captured earlier on this
    /// replica (a history step restoring the selection its step stored), with
    /// no validation: it resolves, or not, like any relative selection.
    func restoreSelection(_ selection: RelativeEditorSelection?) {
        guard !isDetached else { return }
        self.selection = selection
    }

    /// Whether `applyStructural` would accept `command` now: the same
    /// validation, nothing armed or written. The block menu's enabled state.
    func canApplyStructural(_ command: NativeEditCommand) -> Bool {
        (try? prepareStructural(command)) != nil
    }

    private typealias PreparedCommand = (write: () throws -> Data, caret: () -> EditorPosition)

    private func prepareStructural(_ command: NativeEditCommand) throws -> PreparedCommand {
        try requireCompositionBoundary()
        try requireEditableBlock(command.blockID)
        guard nativeCommand == nil, !holdingDurableRemote, !isFlushing, composition == nil,
            revision == command.baseRevision, revision < UInt64.max
        else { throw DocumentEngineError.staleNativeCommand }
        switch command.kind {
        case .moveUp, .moveDown, .moveBlock, .duplicate, .deleteBlock, .insertBlock, .insertSubtrees:
            do {
                return try prepareBlockCommand(command)
            } catch BlockNoteSubtreePayload.Error.tooLarge {
                // Only a paste reports its size; a grown subtree refuses like any unsupported shape.
                if case .insertSubtrees = command.kind { throw DocumentEngineError.payloadTooLarge }
                throw DocumentEngineError.unsupportedNativeInput
            } catch is BlockNoteWriter.Error, is BlockNoteSubtreePayload.Error {
                throw DocumentEngineError.unsupportedNativeInput
            }
        default: break
        }
        // Open source surfaces (PR14) take plain text (via `replaceText`) and
        // history steps only; every structural command refuses them.
        if builder.index.isSourceText(command.blockID) { throw DocumentEngineError.unsupportedNativeInput }
        // A table cell's paragraph (PR11a) takes text and marks only: every
        // structural command refuses it (`structuralTarget` knows no
        // `tableParagraph` schema), and a mark change stays in the paragraph.
        if builder.index.isTableParagraph(command.blockID) { return try prepareCellCommand(command) }
        if case .table(let table) = command.kind { return try prepareTableCommand(command, table) }
        if case .columns(let columns, let expecting) = command.kind {
            return try prepareColumnCommand(command, columns, expecting: expecting)
        }
        if case .insertColumns(let count, let ids, let removing) = command.kind {
            return try prepareInsertColumns(command, count: count, ids: ids, removing: removing)
        }
        if case .insertMedia(let node, let ids, let removing) = command.kind {
            return try prepareInsertMedia(command, node: node, ids: ids, removing: removing)
        }
        if case .insertMediaBatch(let nodes, let placement, let ids, let paragraphID) = command.kind {
            return try prepareInsertMediaBatch(
                command, nodes: nodes, placement: placement, ids: ids, paragraphID: paragraphID)
        }
        if case .insertSourceBlock(let node, let newID, let removing) = command.kind {
            return try prepareInsertSourceBlock(command, node: node, newID: newID, removing: removing)
        }
        if case .insertDivider(let ids, let removing) = command.kind {
            return try prepareInsertDivider(command, ids: ids, removing: removing)
        }
        if case .insertTable(let ids, let removing) = command.kind {
            return try prepareInsertTable(command, ids: ids, removing: removing)
        }
        if case .mediaProps(let props, let expecting) = command.kind {
            return try prepareMediaProps(command, props: props, expecting: expecting)
        }
        if case .insertInlineObject(let object, let range) = command.kind {
            return try prepareInsertInlineObject(command, object, replacing: range)
        }
        if case .insertInlineMath(let range, let source, let trailingSpace) = command.kind {
            return try prepareInsertInlineMath(command, replacing: range, source: source, trailingSpace: trailingSpace)
        }
        if case .pasteInline(let payload, let range) = command.kind {
            return try preparePasteInline(command, payload: payload, range: range)
        }
        if case .markShortcut(let shortcut) = command.kind {
            return try prepareMarkShortcut(command, shortcut)
        }
        // A prop edit (a code block's language) is the one command code accepts.
        let isPropEdit = if case .props = command.kind { true } else { false }
        let (node, units) = try structuralTarget(
            command.blockID, allowCode: isPropEdit,
            allowLossy: Self.lossyAllowance(for: command.kind, blockID: command.blockID))
        let write: () throws -> Data
        // Resolved after the write, against the post-write index.
        let caret: () -> EditorPosition
        func start(_ id: String) -> EditorPosition { EditorPosition(blockID: id, offset: 0, assoc: -1) }
        switch command.kind {
        case .replace:
            throw DocumentEngineError.unsupportedNativeInput
        case .split(let offset, let newID, let open):
            guard !newID.isEmpty, builder.index.entries[newID] == nil, Self.isBoundary(offset, in: units) else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            let toggle = isToggle(command.blockID)
            if Self.listItemNodes.contains(node) || toggle, units.isEmpty {
                // `emptyEnterResets`: a list item or toggle list item becomes a
                // paragraph, a toggle heading a heading (`resetsTo`), children
                // kept. No block is created, so `newID` stays unused.
                write = { try self.resetOnBackspaceOrEnter(command.blockID, node: node) }
                caret = { start(command.blockID) }
            } else if units.isEmpty, try outdentsOnEmptyReturn(command.blockID, open: open) {
                // BlockNote's next Enter rule: an empty nested block outdents
                // (its parent's `emptyChildEnter` is "outdent"). One command.
                write = try lift(command.blockID)
                caret = { start(command.blockID) }
            } else {
                // A toggle keeps its children (closed: `splitKeepsChildren`;
                // open: the text goes into a new first child), so none move.
                if !toggle { try requireMovableChildren(command.blockID) }
                let toggleOpen = toggle ? open.contains(command.blockID) : nil
                write = {
                    try self.writer.splitBlock(block: command.blockID, at: offset, newID: newID, toggleOpen: toggleOpen)
                }
                // At the start of non-empty text the writer inserts the empty
                // block above, so the caret stays with the text, under the old id.
                caret = { start(offset == 0 && !units.isEmpty ? command.blockID : newID) }
            }
        case .join:
            if node != "paragraph" {
                write = { try self.resetOnBackspaceOrEnter(command.blockID, node: node) }
                caret = { start(command.blockID) }
                break
            }
            // BlockNote's `mergeBlocksCommand`: into the block above (the
            // previous sibling's last descendant, or a first child's parent).
            // A nested block outdents only when that merge cannot happen.
            // Across a column group's edge (PR12b) the web moves the block:
            // a column's first block to the end of the previous column or
            // above the group, the block after a group into its last column.
            if let move = try crossing(command.blockID, up: true) {
                write = move
                caret = { start(command.blockID) }
                break
            }
            let index = builder.index
            let list = index.list(of: command.blockID)
            guard let entry = index.entries[command.blockID], let position = index.listPosition(of: command.blockID),
                position > 0,
                // Merging out of any `.lossy` block (styled or locked text) is refused.
                builder.nativeSnapshot(entry).block.fidelity == .modeled
            else { throw DocumentEngineError.unsupportedNativeInput }
            let previousID = list[position - 1]
            let firstChild =
                entry.depth > 0 && index.groupOrder[ObjectIdentifier(entry.group)]?.first == command.blockID
            // The destination is written too: it must be unlocked.
            try requireEditableBlock(previousID)
            let aboveLength: Int
            do {
                aboveLength = try structuralTarget(previousID).units.count
                try requireMovableChildren(command.blockID)
            } catch DocumentEngineError.unsupportedNativeInput where entry.depth > 0 {
                write = try lift(command.blockID)
                caret = { start(command.blockID) }
                break
            }
            if firstChild {
                write = { try self.writer.mergeIntoParent(block: command.blockID) }
                caret = { EditorPosition(blockID: previousID, offset: aboveLength, assoc: -1) }
                break
            }
            write = { try self.writer.joinBlocks(block: command.blockID) }
            // An empty block above with the same type and props is removed
            // instead and the source keeps its id: the caret is its start.
            caret = {
                self.builder.index.entries[previousID] != nil
                    ? EditorPosition(blockID: previousID, offset: aboveLength, assoc: -1) : start(command.blockID)
            }
        case .indent:
            // `sinkListItem`: under the previous sibling, which must be a
            // readable block of the same group; the moved subtree must stay
            // within `maxNestingDepth`. A locked text block never moves.
            guard !isLocked(command.blockID) else { throw DocumentEngineError.unsupportedNativeInput }
            let index = builder.index
            guard let entry = index.entries[command.blockID],
                let siblings = index.groupOrder[ObjectIdentifier(entry.group)],
                let at = siblings.firstIndex(of: command.blockID), at > 0,
                let previous = index.entries[siblings[at - 1]], previous.isSimpleContainer,
                let previousFidelity = Optional(builder.nativeSnapshot(previous).block.fidelity),
                !previousFidelity.isOpaque, !previousFidelity.isLockedText
            else { throw DocumentEngineError.unsupportedNativeInput }
            // Never under a table, and never a table one level down.
            guard !isTable(previous.id), !movesTable(command.blockID, including: { $0 > entry.depth }) else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            try requireEditableBlock(previous.id)
            let deepest = try requireMovable(command.blockID, including: { $0 > entry.depth })
            guard deepest <= BlockNoteWriter.maxNestingDepth else { throw DocumentEngineError.unsupportedNativeInput }
            let item = entry.containerItem
            let offset = try caretOffset(in: command.blockID)
            write = { try self.writer.sinkListItem(in: try self.writer.indexedTarget(item, id: command.blockID)) }
            caret = { EditorPosition(blockID: command.blockID, offset: offset, assoc: -1) }
        case .outdent:
            guard !isLocked(command.blockID) else { throw DocumentEngineError.unsupportedNativeInput }
            let offset = try caretOffset(in: command.blockID)
            write = try lift(command.blockID)
            caret = { EditorPosition(blockID: command.blockID, offset: offset, assoc: -1) }
        case .range(let range):
            // Delete at the end of the block before a group (PR12b): the web
            // pulls the group's first block out to after it.
            if range.replacement.isEmpty, range.endOffset == 0, range.startOffset == units.count,
                builder.index.isColumnGroup(range.endBlockID),
                let move = try pullFirstBlock(of: range.endBlockID, after: command.blockID)
            {
                write = move
                caret = { EditorPosition(blockID: command.blockID, offset: range.startOffset, assoc: -1) }
                break
            }
            // Every block the range touches is validated before arming: an
            // opaque block, a placeholder, code, nested children, inline nodes
            // or a toggle heading anywhere refuses the whole command.
            let index = builder.index
            let list = index.list(of: command.blockID)
            guard index.sameList(command.blockID, range.endBlockID),
                let lower = index.listPosition(of: command.blockID),
                let upper = index.listPosition(of: range.endBlockID), lower <= upper,
                let group = index.entries[command.blockID]?.group
            else { throw DocumentEngineError.unsupportedNativeInput }
            var endUnits = units
            // A toggle's split depends on its view state: a range touching one is refused.
            guard !isToggle(command.blockID) else { throw DocumentEngineError.unsupportedNativeInput }
            for position in stride(from: lower + 1, through: upper, by: 1) {
                // Siblings of one group only: a range across depths, or over a
                // block with children it would delete, waits for subtree commands.
                guard index.entries[list[position]]?.group === group else {
                    throw DocumentEngineError.unsupportedNativeInput
                }
                try requireEditableBlock(list[position])
                endUnits = try structuralTarget(list[position]).units
                guard !isToggle(list[position]) else { throw DocumentEngineError.unsupportedNativeInput }
            }
            let lines = NativeRangeCommand.lines(of: range.replacement)
            let ids = range.newBlockIDs
            guard Self.isBoundary(range.startOffset, in: units), Self.isBoundary(range.endOffset, in: endUnits),
                lower < upper || range.startOffset < range.endOffset
                    || (range.startOffset == range.endOffset && !range.replacement.isEmpty),
                // "\n" is the only separator; the coordinator normalizes line breaks.
                !range.replacement.unicodeScalars.contains(where: {
                    $0.value == 0xfffc || ($0 != "\n" && CharacterSet.newlines.contains($0))
                }),
                ids.count == lines.count - 1, Set(ids).count == ids.count,
                ids.allSatisfy({ !$0.isEmpty && index.entries[$0] == nil }),
                let first = index.entries[command.blockID]?.containerItem,
                let last = index.entries[range.endBlockID]?.containerItem
            else { throw DocumentEngineError.unsupportedNativeInput }
            // The first line is typed at `startOffset`, so it takes typing's marks: a link does not grow from
            // its end. Nil when Yjs inherits the same, so those writes keep their bytes.
            var marks: YTextAttributes?
            if let start = index.entries[command.blockID], start.isSimpleText {
                let replaced = range.startOffset..<(lower == upper ? range.endOffset : units.count)
                let typing =
                    replaced.isEmpty
                    ? NativeMarkSelection.typing(start.runs, at: range.startOffset)
                    : NativeMarkSelection.typing(start.runs, replacing: replaced)
                if !NativeMarkSelection.same(typing, NativeMarkSelection.inherited(start.runs, at: range.startOffset)) {
                    marks = YTextAttributes(typing.map { ($0.key, $0.valueJSON) })
                }
            }
            write = {
                try self.writer.replaceRange(
                    from: try self.writer.indexedTarget(first, id: command.blockID), at: range.startOffset,
                    to: try self.writer.indexedTarget(last, id: range.endBlockID), at: range.endOffset,
                    lines: lines, newIDs: ids, marks: marks)
            }
            caret = {
                guard let id = ids.last, let line = lines.last else {
                    return EditorPosition(
                        blockID: command.blockID, offset: range.startOffset + lines[0].utf16.count, assoc: -1)
                }
                return EditorPosition(blockID: id, offset: line.utf16.count, assoc: -1)
            }
        case .marks(let marks):
            // A mark change over a range that may span blocks. Every block with
            // text in the range is validated before arming, as `.range` does;
            // an end at the next block's start touches nothing there. Only the
            // named attributes change ("null" removes), so the text is never
            // touched and the patch is marks-only.
            let index = builder.index
            let list = index.list(of: command.blockID)
            guard index.sameList(command.blockID, marks.endBlockID),
                let lower = index.listPosition(of: command.blockID),
                let upper = index.listPosition(of: marks.endBlockID), lower <= upper, !marks.attributes.isEmpty,
                marks.attributes.allSatisfy({ Self.isMarkValue($0) })
            else { throw DocumentEngineError.unsupportedNativeInput }
            var segments: [(item: YItem, id: String, range: Range<Int>)] = []
            for position in lower...upper {
                let id = list[position]
                if position == upper, position > lower, marks.endOffset == 0 { break }
                if position > lower { try requireEditableBlock(id) }
                let blockUnits = position == lower ? units : try structuralTarget(id, allowLossy: .any).units
                let start = position == lower ? marks.startOffset : 0
                let end = position == upper ? marks.endOffset : blockUnits.count
                guard Self.isBoundary(start, in: blockUnits), Self.isBoundary(end, in: blockUnits), start <= end,
                    let item = index.entries[id]?.containerItem
                else { throw DocumentEngineError.unsupportedNativeInput }
                if start < end { segments.append((item, id, start..<end)) }
            }
            guard !segments.isEmpty else { throw DocumentEngineError.unsupportedNativeInput }
            let attributes = YTextAttributes(marks.attributes.map { ($0.key, $0.valueJSON) })
            write = {
                try self.writer.transaction { _ in
                    for segment in segments {
                        let target = try self.writer.indexedTarget(segment.item, id: segment.id)
                        try self.writer.formatRange(in: target, range: segment.range, attributes: attributes)
                    }
                }
            }
            // The surface keeps the selection; this is its start.
            caret = { EditorPosition(blockID: command.blockID, offset: marks.startOffset, assoc: -1) }
        case .props(let props):
            // Its own intent, never a type change: every key must be one this
            // block type edits, with a valid value, before arming.
            guard !props.isEmpty, Set(props.map(\.key)).count == props.count,
                props.allSatisfy({ Self.isPropEdit($0, on: node) }),
                let item = builder.index.entries[command.blockID]?.containerItem
            else { throw DocumentEngineError.unsupportedNativeInput }
            write = {
                try self.writer.setBlockProps(
                    in: try self.writer.indexedTarget(item, id: command.blockID),
                    props: props.map { ($0.key, $0.value) })
            }
            caret = { start(command.blockID) }
        case .blockType(let type, let props, let removing):
            // A prose block becomes one of the slash menu's types, the "/query" or markdown
            // prefix removed in the same transaction (BlockNote clears the query, then
            // `updateBlock`s the now-empty block). Both the slash menu and the formatting
            // bar's style menu reach it; a markdown shortcut only ever starts at a paragraph.
            // `props` are the new type's own overrides (a heading's level, a code block's
            // language).
            guard Self.slashTypes.contains(node), Self.slashTypes.contains(type),
                props.allSatisfy({ Self.isPropEdit($0, on: type) }),
                Self.isBoundary(removing.lowerBound, in: units), Self.isBoundary(removing.upperBound, in: units),
                let item = builder.index.entries[command.blockID]?.containerItem
            else { throw DocumentEngineError.unsupportedNativeInput }
            write = {
                try self.writer.transaction { _ in
                    let target = try self.writer.indexedTarget(item, id: command.blockID)
                    if !removing.isEmpty {
                        try self.writer.replaceText(
                            in: target, range: removing, with: "")
                    }
                    try self.writer.setBlockType(in: target, to: type, props: props.map { ($0.key, $0.value) })
                }
            }
            caret = { EditorPosition(blockID: command.blockID, offset: removing.lowerBound, assoc: -1) }
        case .moveUp, .moveDown, .moveBlock, .duplicate, .deleteBlock, .insertBlock, .insertSubtrees:
            throw DocumentEngineError.unsupportedNativeInput  // prepared above
        case .seedEmptyParagraph:
            throw DocumentEngineError.unsupportedNativeInput  // `seedEmptyParagraph`
        case .undo, .redo:
            throw DocumentEngineError.unsupportedNativeInput  // `applyHistoryStep`
        case .lineBreak, .table, .columns, .insertColumns, .insertMedia, .insertMediaBatch, .insertSourceBlock,
            .insertDivider, .insertTable, .mediaProps, .insertInlineObject, .insertInlineMath, .pasteInline,
            .markShortcut:
            throw DocumentEngineError.unsupportedNativeInput  // cells, tables, groups, media and inline atoms, prepared above
        }
        return (write, caret)
    }

    private static let listItemNodes: Set<String> = ["bulletListItem", "numberedListItem", "checkListItem"]

    /// BlockNote's `resetsTo` (Backspace at the start, Enter in an empty block
    /// that `emptyEnterResets`): a toggle heading becomes a regular heading
    /// (one prop), anything else a paragraph. Children stay.
    /// A cell paragraph takes text, marks and hard breaks (PR11b): `.marks`
    /// within the paragraph and `.lineBreak` (Shift-Return, BlockNote's
    /// `setHardBreak`). Every other command refuses it.
    private func prepareCellCommand(_ command: NativeEditCommand) throws -> PreparedCommand {
        guard builder.index.isCanonical, let entry = builder.index.entries[command.blockID], isCellText(entry),
            entry.isProjectable
        else { throw DocumentEngineError.unsupportedNativeInput }
        let units = textUnits(entry)
        let target = try textTarget(entry)
        switch command.kind {
        case .marks(let marks):
            guard marks.endBlockID == command.blockID, !marks.attributes.isEmpty,
                marks.attributes.allSatisfy({ Self.isMarkValue($0) }), marks.startOffset < marks.endOffset,
                Self.isBoundary(marks.startOffset, in: units), Self.isBoundary(marks.endOffset, in: units)
            else { throw DocumentEngineError.unsupportedNativeInput }
            let attributes = YTextAttributes(marks.attributes.map { ($0.key, $0.valueJSON) })
            return (
                write: {
                    try self.writer.formatRange(
                        in: target, range: marks.startOffset..<marks.endOffset, attributes: attributes)
                },
                caret: { EditorPosition(blockID: command.blockID, offset: marks.startOffset, assoc: -1) }
            )
        case .lineBreak(let offset):
            guard Self.isBoundary(offset, in: units) else { throw DocumentEngineError.unsupportedNativeInput }
            return (
                write: { try self.writer.insertHardBreak(in: target, at: offset) },
                caret: { EditorPosition(blockID: command.blockID, offset: offset + 1, assoc: -1) }
            )
        case .insertInlineObject(let object, let range):
            return try prepareInsertInlineObject(command, object, replacing: range)
        case .insertInlineMath(let range, let source, let trailingSpace):
            return try prepareInsertInlineMath(command, replacing: range, source: source, trailingSpace: trailingSpace)
        case .pasteInline(let payload, let range):
            return try preparePasteInline(command, payload: payload, range: range)
        case .markShortcut(let shortcut):
            return try prepareMarkShortcut(command, shortcut)
        default:
            throw DocumentEngineError.unsupportedNativeInput
        }
    }

    private func prepareMarkShortcut(
        _ command: NativeEditCommand, _ shortcut: NativeMarkShortcutCommand
    ) throws -> PreparedCommand {
        guard builder.index.isCanonical, let entry = builder.index.entries[command.blockID] else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        let units: [UInt16]
        let runs: [InlineRun]
        if isCellText(entry) {
            guard entry.isProjectable else { throw DocumentEngineError.unsupportedNativeInput }
            units = textUnits(entry)
            if !entry.isSimpleText, let element = entry.element {
                runs = TableGrid.paragraphRuns(element) ?? []
            } else {
                runs = entry.runs
            }
        } else {
            units = try structuralTarget(
                command.blockID, allowCode: false,
                allowLossy: Self.lossyAllowance(for: command.kind, blockID: command.blockID)
            ).units
            runs = entry.runs
        }
        let match = shortcut.match
        let delimiterUnits = Array(match.delimiter.utf16)
        guard !shortcut.attributes.isEmpty,
            shortcut.attributes.allSatisfy({ Self.isMarkValue($0) }),
            match.delimiterLength > 0,
            delimiterUnits.count == match.delimiterLength,
            match.fullRange.lowerBound >= 0, match.fullRange.upperBound <= units.count,
            match.fullRange.count > 2 * match.delimiterLength
        else { throw DocumentEngineError.unsupportedNativeInput }
        let bodyRange = match.bodyRange
        let openRange = match.openingRange
        let closeRange = match.closingRange
        guard Self.isBoundary(openRange.lowerBound, in: units),
            Self.isBoundary(bodyRange.lowerBound, in: units),
            Self.isBoundary(bodyRange.upperBound, in: units),
            Self.isBoundary(closeRange.upperBound, in: units),
            Array(units[openRange]) == delimiterUnits,
            Array(units[closeRange]) == delimiterUnits,
            InlineMarkShortcutMatch.hasVisibleBody(units[bodyRange])
        else { throw DocumentEngineError.unsupportedNativeInput }
        guard
            !NativeMarkSelection.spans(runs).contains(where: {
                $0.range.overlaps(match.fullRange) && $0.marks.contains { $0.key == "code" }
            })
        else { throw DocumentEngineError.unsupportedNativeInput }
        let target = try textTarget(entry)
        let attributes = YTextAttributes(shortcut.attributes.map { ($0.key, $0.valueJSON) })
        let caretOffset = match.fullRange.lowerBound + bodyRange.count
        return (
            write: {
                try self.writer.transaction { _ in
                    // Format body first, then delete closing delimiter before opening
                    // delimiter so every earlier offset stays valid.
                    try self.writer.formatRange(in: target, range: bodyRange, attributes: attributes)
                    try self.writer.replaceText(in: target, range: closeRange, with: "")
                    try self.writer.replaceText(in: target, range: openRange, with: "")
                }
            },
            caret: { EditorPosition(blockID: command.blockID, offset: caretOffset, assoc: -1) }
        )
    }

    private func prepareInsertInlineObject(
        _ command: NativeEditCommand, _ object: NativeInlineObject, replacing range: Range<Int>
    ) throws -> PreparedCommand {
        guard builder.index.isCanonical, let entry = builder.index.entries[command.blockID] else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        let units: [UInt16]
        if isCellText(entry) {
            guard entry.isProjectable else { throw DocumentEngineError.unsupportedNativeInput }
            units = textUnits(entry)
        } else {
            units = try structuralTarget(command.blockID, allowLossy: .any).units
        }
        guard range.lowerBound <= range.upperBound,
            Self.isBoundary(range.lowerBound, in: units),
            Self.isBoundary(range.upperBound, in: units)
        else { throw DocumentEngineError.unsupportedNativeInput }
        let target = try textTarget(entry)
        return (
            write: { try self.writer.insertInlineObject(object, in: target, replacing: range) },
            caret: { EditorPosition(blockID: command.blockID, offset: range.lowerBound + 1, assoc: -1) }
        )
    }

    private func prepareInsertInlineMath(
        _ command: NativeEditCommand, replacing range: Range<Int>, source: String, trailingSpace: Bool
    ) throws -> PreparedCommand {
        guard builder.index.isCanonical, let entry = builder.index.entries[command.blockID],
            !source.unicodeScalars.contains(where: { $0.value == 0xfffc || CharacterSet.newlines.contains($0) })
        else { throw DocumentEngineError.unsupportedNativeInput }
        let units: [UInt16]
        if isCellText(entry) {
            guard entry.isProjectable else { throw DocumentEngineError.unsupportedNativeInput }
            units = textUnits(entry)
        } else {
            units = try structuralTarget(command.blockID, allowLossy: .any).units
        }
        guard range.lowerBound <= range.upperBound,
            Self.isBoundary(range.lowerBound, in: units),
            Self.isBoundary(range.upperBound, in: units)
        else { throw DocumentEngineError.unsupportedNativeInput }
        let target = try textTarget(entry)
        let caretOffset = range.lowerBound + 1 + (trailingSpace ? 1 : 0)
        return (
            write: {
                try self.writer.insertInlineMath(
                    in: target, replacing: range, source: source, trailingSpace: trailingSpace)
            },
            caret: { EditorPosition(blockID: command.blockID, offset: caretOffset, assoc: -1) }
        )
    }

    private func preparePasteInline(
        _ command: NativeEditCommand, payload: Data, range: NativeRangeCommand
    ) throws -> PreparedCommand {
        let lines: [[BlockNoteWriter.Copy]]
        do {
            lines = try BlockNoteInlinePayload.decode(payload)
        } catch BlockNoteSubtreePayload.Error.tooLarge {
            throw DocumentEngineError.payloadTooLarge
        } catch {
            throw DocumentEngineError.unsupportedNativeInput
        }
        let totalUTF16 = lines.reduce(0) { sum, line in
            let lineCount = Self.payloadUTF16Count(of: line)
            return sum > NativeClipboard.maxPasteUTF16 ? sum : sum + lineCount
        }
        guard totalUTF16 <= NativeClipboard.maxPasteUTF16, lines.count <= NativeClipboard.maxPasteLines else {
            throw DocumentEngineError.payloadTooLarge
        }
        let index = builder.index
        guard index.isCanonical, let entry = index.entries[command.blockID] else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        if isCellText(entry) {
            guard entry.isProjectable, lines.count == 1, range.endBlockID == command.blockID,
                range.newBlockIDs.isEmpty
            else { throw DocumentEngineError.unsupportedNativeInput }
            let units = textUnits(entry)
            guard Self.isBoundary(range.startOffset, in: units), Self.isBoundary(range.endOffset, in: units),
                range.startOffset < range.endOffset || !lines[0].isEmpty
            else { throw DocumentEngineError.unsupportedNativeInput }
            let target = try textTarget(entry)
            let insertedCount = Self.utf16Count(of: lines[0])
            return (
                write: {
                    try self.writer.insertInlineSlice(
                        from: target, at: range.startOffset, to: target, at: range.endOffset, lines: lines,
                        newIDs: [])
                },
                caret: {
                    EditorPosition(blockID: command.blockID, offset: range.startOffset + insertedCount, assoc: -1)
                }
            )
        }
        if entry.element?.typeRef == .xmlElement(nodeName: "codeBlock"), range.endBlockID == command.blockID,
            range.newBlockIDs.isEmpty
        {
            // Single-line inline paste into one code block touches only its text.
            let (_, units) = try structuralTarget(command.blockID, allowCode: true, allowLossy: .any)
            guard Self.isBoundary(range.startOffset, in: units), Self.isBoundary(range.endOffset, in: units),
                range.startOffset <= range.endOffset,
                range.startOffset < range.endOffset || !lines.allSatisfy(\.isEmpty)
            else { throw DocumentEngineError.unsupportedNativeInput }
            let target = try textTarget(entry)
            let plainText = BlockNoteWriter.plainText(of: lines)
            guard plainText.utf16.count <= NativeClipboard.maxPasteUTF16 else {
                throw DocumentEngineError.payloadTooLarge
            }
            let insertedCount = plainText.utf16.count
            return (
                write: {
                    try self.writer.insertInlineSlice(
                        from: target, at: range.startOffset, to: target, at: range.endOffset, lines: lines,
                        newIDs: [])
                },
                caret: {
                    EditorPosition(blockID: command.blockID, offset: range.startOffset + insertedCount, assoc: -1)
                }
            )
        }
        let startAllowance: LossyAllowance =
            if range.endBlockID != command.blockID {
                .none
            } else if lines.count > 1 {
                .styled
            } else {
                .any
            }
        let (_, startUnits) = try structuralTarget(command.blockID, allowLossy: startAllowance)
        let list = index.list(of: command.blockID)
        guard index.sameList(command.blockID, range.endBlockID),
            let lower = index.listPosition(of: command.blockID),
            let upper = index.listPosition(of: range.endBlockID), lower <= upper,
            !isToggle(command.blockID)
        else { throw DocumentEngineError.unsupportedNativeInput }
        let group = entry.group
        var endUnits = startUnits
        for position in stride(from: lower + 1, through: upper, by: 1) {
            guard index.entries[list[position]]?.group === group else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            try requireEditableBlock(list[position])
            endUnits = try structuralTarget(list[position]).units
            guard !isToggle(list[position]) else { throw DocumentEngineError.unsupportedNativeInput }
        }
        let ids =
            range.newBlockIDs.isEmpty && lines.count > 1
            ? (1..<lines.count).map { _ in UUID().uuidString.lowercased() }
            : range.newBlockIDs
        let used = ids.isEmpty ? [] : usedIDs()
        guard Self.isBoundary(range.startOffset, in: startUnits), Self.isBoundary(range.endOffset, in: endUnits),
            lower < upper || range.startOffset < range.endOffset
                || (range.startOffset == range.endOffset && !lines.allSatisfy(\.isEmpty)),
            ids.count == lines.count - 1, Set(ids).count == ids.count,
            ids.allSatisfy({ isUnused($0, in: used) }),
            let first = index.entries[command.blockID]?.containerItem,
            let last = index.entries[range.endBlockID]?.containerItem
        else { throw DocumentEngineError.unsupportedNativeInput }
        let singleInsertedCount = Self.utf16Count(of: lines[0])
        let lastLineCount = lines.last.map(Self.utf16Count(of:)) ?? 0
        return (
            write: {
                try self.writer.insertInlineSlice(
                    from: try self.writer.indexedTarget(first, id: command.blockID), at: range.startOffset,
                    to: try self.writer.indexedTarget(last, id: range.endBlockID), at: range.endOffset,
                    lines: lines, newIDs: ids)
            },
            caret: {
                guard let id = ids.last else {
                    return EditorPosition(
                        blockID: command.blockID, offset: range.startOffset + singleInsertedCount, assoc: -1)
                }
                return EditorPosition(blockID: id, offset: lastLineCount, assoc: -1)
            }
        )
    }

    private static func utf16Count(of copies: [BlockNoteWriter.Copy]) -> Int {
        var total = 0
        for copy in copies {
            switch copy {
            case .text(let values):
                for value in values {
                    switch value {
                    case .run(let run): total += run.text.utf16.count
                    case .embed: total += 1
                    }
                }
            case .element:
                total += 1
            }
        }
        return total
    }

    /// Recursive payload UTF-16 budget including inline `<math>` child text,
    /// matching `BlockNoteTableCommands.textSize`.
    private static func payloadUTF16Count(of copies: [BlockNoteWriter.Copy]) -> Int {
        var total = 0
        for copy in copies {
            switch copy {
            case .text(let values):
                for value in values {
                    switch value {
                    case .run(let run): total += run.text.utf16.count
                    case .embed: total += 1
                    }
                }
            case .element(_, _, let children):
                total += 1 + payloadUTF16Count(of: children)
            }
            if total > NativeClipboard.maxPasteUTF16 { return total }
        }
        return total
    }

    /// A table structure command (PR11b) on a familiar table block, prepared
    /// whole (every refusal before arming) and written in one transaction.
    private func prepareTableCommand(_ command: NativeEditCommand, _ table: BlockNoteTableCommand) throws
        -> PreparedCommand
    {
        guard builder.index.isCanonical, let entry = builder.index.entries[command.blockID],
            !builder.index.isTableParagraph(command.blockID), let element = entry.element,
            element.typeRef == .xmlElement(nodeName: "table")
        else { throw DocumentEngineError.unsupportedNativeInput }
        var model: TableModel
        do {
            model = try writer.prepareTable(table, table: element, block: command.blockID)
        } catch {
            throw DocumentEngineError.unsupportedNativeInput
        }
        return (
            write: {
                try self.writer.transaction { tx in
                    try model.write(tx, into: element, writer: self.writer, block: command.blockID)
                }
            },
            caret: { EditorPosition(blockID: command.blockID, offset: 0, assoc: -1) }
        )
    }

    /// A text entry's UTF-16 units as the surface shows them: a cell
    /// paragraph's hard breaks are one "\n" each, as wide as the writer's
    /// inline part.
    private func textUnits(_ entry: BlockIndex.Entry) -> [UInt16] {
        guard isCellText(entry), !entry.isSimpleText, let element = entry.element else {
            return entry.runs.flatMap { Array($0.text.utf16) }
        }
        return (TableGrid.paragraphRuns(element) ?? []).flatMap { Array($0.text.utf16) }
    }

    /// A table (PR11a) or media block (PR13a): the shadow spells one only as
    /// a root block without children, so no command may nest one or give one
    /// children.
    private func isTable(_ blockID: String) -> Bool {
        guard case .xmlElement(let node)? = builder.index.entries[blockID]?.element?.typeRef else { return false }
        return BlockNoteWriter.rootOnlyNodes.contains(node)
    }

    /// Whether the blocks a move takes (`blockID` and the following ones
    /// `including` accepts, as `requireMovable` walks them) hold a table.
    private func movesTable(_ blockID: String, including: (Int) -> Bool) -> Bool {
        let index = builder.index
        let list = index.list(of: blockID)
        guard var position = index.listPosition(of: blockID) else { return false }
        repeat {
            if isTable(list[position]) { return true }
            position += 1
        } while position < list.count && including(index.entries[list[position]]?.depth ?? -1)
        return false
    }

    /// Whether pasted containers would put a table or media block below the
    /// root (or a column's top level) or give one children. A pasted column
    /// group's columns are walked too (PR13a review W2), their blocks at their
    /// column's top level.
    private static func nestsTable(_ copies: [BlockNoteWriter.Copy], depth: Int) -> Bool {
        copies.contains { copy in
            if case .element("columnList", _, let columns) = copy {
                return columns.contains { column in
                    guard case .element("column", _, let blocks) = column else { return false }
                    return nestsTable(blocks, depth: 0)
                }
            }
            guard case .element("blockContainer", _, let children) = copy else { return false }
            if case .element(let node, _, _)? = children.first, BlockNoteWriter.rootOnlyNodes.contains(node),
                depth > 0 || children.count > 1
            {
                return true
            }
            return children.dropFirst().contains { child in
                guard case .element("blockGroup", _, let inner) = child else { return false }
                return nestsTable(inner, depth: depth + 1)
            }
        }
    }

    /// An open table's paragraph (PR11a): a text target with no block schema.
    private func isCellText(_ entry: BlockIndex.Entry) -> Bool {
        builder.index.isTableParagraph(entry.id) && entry.element?.typeRef == .xmlElement(nodeName: "tableParagraph")
    }

    /// An open source surface (PR14): `mathBlock`, `diagram`, or inline `math`.
    private func isSourceText(_ entry: BlockIndex.Entry) -> Bool {
        builder.index.isSourceText(entry.id)
    }

    /// The writer's target for a text entry: a block, or an open table's paragraph.
    private func textTarget(_ entry: BlockIndex.Entry) throws -> BlockNoteWriter.Target {
        isCellText(entry)
            ? try writer.tableParagraphTarget(entry.containerItem, id: entry.id)
            : try writer.indexedTarget(entry.containerItem, id: entry.id)
    }

    // MARK: - Open tables (PR11a)

    /// Indexes table `blockID`'s paragraphs as text targets for a table
    /// surface. Writes nothing and delivers nothing. False for anything but a
    /// familiar table of this index.
    @discardableResult
    func openTable(_ blockID: String) -> Bool {
        guard !isDetached, builder.index.isCanonical else { return false }
        return builder.openTable(blockID)
    }

    func closeTable(_ blockID: String) {
        builder.closeTable(blockID)
    }

    /// The open table's paragraphs, in grid order (empty once it is gone or
    /// unfamiliar); nil when it is not open.
    func tableParagraphs(_ blockID: String) -> [BlockSnapshot]? {
        guard let ids = builder.index.openTables[blockID] else { return nil }
        return ids.compactMap { builder.index.entries[$0].map { BlockSnapshot(builder.nativeSnapshot($0)) } }
    }

    /// The grid of table `blockID` as the replica holds it now; `full`
    /// (PR11c, the viewer) reads one past the editing bound, still unfamiliar.
    func tableGrid(_ blockID: String, full: Bool = false) -> TableGrid? {
        guard !isDetached, let element = builder.index.entries[blockID]?.element,
            element.typeRef == .xmlElement(nodeName: "table")
        else { return nil }
        return TableGrid.read(element, limit: full ? TableGrid.maxViewerCells : TableGrid.maxCells)
    }

    /// The clipboard of familiar table `blockID`'s CellSelection
    /// `from`...`to` (PR11c): BlockNote's HTML and Markdown and Schrift's
    /// lossless payload. Never writes the replica.
    func tableCopy(
        _ blockID: String, from: TableSlot, to: TableSlot, interlinkingOrigin: String? = nil
    ) -> TableCopy? {
        guard !isDetached, let element = builder.index.entries[blockID]?.element,
            element.typeRef == .xmlElement(nodeName: "table"), TableGrid.read(element).isFamiliar,
            let model = try? TableModel(table: element, block: blockID),
            let grid = try? model.contentGrid(from: from, to: to)
        else { return nil }
        return TableClipboard.copy(
            grid, tableProps: YBlockProjection.props(of: element) ?? [], serverOrigin: interlinkingOrigin)
    }

    // MARK: - Open column groups (PR12a)

    /// Indexes column group `blockID`'s blocks for column surfaces. Writes
    /// nothing and delivers nothing. False for anything but a familiar group
    /// of this index.
    @discardableResult
    func openColumns(_ blockID: String) -> Bool {
        guard !isDetached, builder.index.isCanonical else { return false }
        return builder.openColumns(blockID)
    }

    func closeColumns(_ blockID: String) {
        builder.closeColumns(blockID)
    }

    /// An open column's blocks, in preorder (empty once it is gone); nil
    /// when its group is not open.
    func columnBlocks(_ columnID: String) -> [BlockSnapshot]? {
        guard let ids = builder.index.columnOrders[columnID] else {
            let open = builder.index.openGroups.values.contains { $0.contains(columnID) }
            return open ? [] : nil
        }
        return ids.compactMap { builder.index.entries[$0].map { BlockSnapshot(builder.nativeSnapshot($0)) } }
    }

    /// The open column `blockID` is a block of, if any.
    func column(of blockID: String) -> String? { builder.index.columnOf[blockID] }

    /// Column group `blockID` as the replica holds it now.
    func columnGroup(_ blockID: String) -> ColumnGroup? {
        guard !isDetached, let entry = builder.index.entries[blockID], builder.index.isColumnGroup(blockID) else {
            return nil
        }
        return ColumnGroup.read(entry.container, id: blockID)
    }

    // MARK: - Open source surfaces (PR14)

    /// Opens `mathBlock`, `diagram`, or inline `math` as a scoped source text target.
    /// Returns its synthetic id (`"\(ownerID)\u{2}\(client).\(clock)"`), or nil
    /// when missing or unfamiliar.
    @discardableResult
    func openSource(_ target: SourceTarget) -> String? {
        guard !isDetached, builder.index.isCanonical else { return nil }
        return builder.openSource(target)
    }

    func closeSource(_ id: String) {
        builder.closeSource(id)
    }

    func sourceSnapshot(_ id: String) -> [BlockSnapshot]? {
        builder.sourceSnapshot(id)
    }

    func inlineMathTarget(blockID: String, utf16Offset: Int) -> SourceTarget? {
        guard !isDetached else { return nil }
        return builder.inlineMathTarget(blockID: blockID, utf16Offset: utf16Offset)
    }

    func sourceKind(_ id: String) -> NativeSourceKind? {
        builder.sourceKind(id)
    }

    // MARK: - Column group structure (PR12b)

    /// Fresh block ids for blocks the engine adds itself (a column a move
    /// empties keeps an empty paragraph). Tests fix it.
    var newBlockID: () -> String = { UUID().uuidString }

    /// The web's move of `blockID` across a column group's edge, as Move up
    /// (`up`) or Move down and Backspace write it (`getInsertionPos`):
    /// - a block next to a group goes into it: Move down to the top of its
    ///   first column, Move up (and Backspace) to the end of its last column;
    /// - a column's first block, moving up, goes to the end of the previous
    ///   column, or above the group from the first column; a column's last
    ///   block, moving down, to the top of the next column, or below the
    ///   group from the last column.
    /// Nil when the move does not cross an edge. Throws when it would but
    /// cannot (a group moving into a group, a locked or unreadable block).
    private func crossing(_ blockID: String, up: Bool) throws -> (() throws -> Data)? {
        let index = builder.index
        guard index.isCanonical, let entry = index.entries[blockID],
            let siblings = index.groupOrder[ObjectIdentifier(entry.group)],
            let at = siblings.firstIndex(of: blockID)
        else { return nil }
        let destination: (type: YType, left: YItem?)
        let neighbour = up ? (at > 0 ? siblings[at - 1] : nil) : (at + 1 < siblings.count ? siblings[at + 1] : nil)
        if let neighbour, index.isColumnGroup(neighbour), let list = index.entries[neighbour]?.container {
            let columns = writer.children(list)
            guard let column = up ? columns.last : columns.first, case .type(let type) = column.content else {
                return nil
            }
            destination = (type, up ? writer.children(type).last : nil)
        } else if neighbour == nil, entry.parentID == nil, index.columnOf[blockID] != nil,
            let listItem = entry.group.item?.parentType?.item, case .type(let list) = listItem.content,
            let outer = listItem.parentType
        {
            let columns = writer.children(list)
            guard let column = columns.firstIndex(where: { $0 === entry.group.item }) else { return nil }
            if up {
                if column > 0, case .type(let previous) = columns[column - 1].content {
                    destination = (previous, writer.children(previous).last)
                } else {
                    destination = (outer, listItem.left)
                }
            } else if column + 1 < columns.count, case .type(let next) = columns[column + 1].content {
                destination = (next, nil)
            } else {
                destination = (outer, listItem)
            }
        } else {
            return nil
        }
        // A group never goes into a column.
        guard !index.isColumnGroup(blockID) else { throw DocumentEngineError.unsupportedNativeInput }
        _ = try requireMovable(blockID, including: { $0 > entry.depth })
        let item = entry.containerItem
        let pad = newBlockID()
        return {
            try self.writer.moveAcross(item, id: blockID, into: destination.type, after: destination.left, padID: pad)
        }
    }

    /// Delete at the end of `blockID`, the root block before group `groupID`:
    /// the web pulls the group's first column's first block out to after it.
    private func pullFirstBlock(of groupID: String, after blockID: String) throws -> (() throws -> Data)? {
        let index = builder.index
        guard let entry = index.entries[blockID], entry.depth == 0, index.columnOf[blockID] == nil,
            let siblings = index.groupOrder[ObjectIdentifier(entry.group)], let at = siblings.firstIndex(of: blockID),
            at + 1 < siblings.count, siblings[at + 1] == groupID, let list = index.entries[groupID]?.container,
            ColumnGroup.read(list, id: groupID).isFamiliar,
            case .type(let column)? = writer.children(list).first?.content,
            let first = writer.children(column).first, case .type(let pulled) = first.content,
            let pulledID = BlockIndex.blockID(of: pulled)
        else { return nil }
        // Every block it takes along must be readable: a copy that drops nothing.
        let copy = try writer.snapshot(pulled, block: pulledID, depth: 0)
        _ = try BlockNoteSubtreePayload.validate([copy])
        // A block with a prop the editor does not know never moves (A1). A closed
        // group is not indexed, so `isLocked` cannot see it: read the copy too.
        // Refused, not skipped: falling through would take the generic range path.
        guard !isLocked(pulledID), !hasUnknownProp(copy) else { throw DocumentEngineError.unsupportedNativeInput }
        let left = entry.containerItem
        let pad = newBlockID()
        return { try self.writer.moveAcross(first, id: pulledID, into: entry.group, after: left, padID: pad) }
    }

    /// A column structure command on familiar, modeled group `command.blockID`,
    /// validated whole before arming.
    private func prepareColumnCommand(
        _ command: NativeEditCommand, _ columns: BlockNoteColumnCommand, expecting: [String]?
    ) throws -> PreparedCommand {
        let index = builder.index
        guard index.isCanonical, index.isColumnGroup(command.blockID), let entry = index.entries[command.blockID],
            !builder.nativeSnapshot(entry).block.fidelity.isOpaque
        else { throw DocumentEngineError.unsupportedNativeInput }
        let group = ColumnGroup.read(entry.container, id: command.blockID)
        // Indices address the columns the command was made for: a peer's change
        // since (a column added, removed or moved) refuses it (PR12b review).
        if let expecting, expecting != group.columns.map(\.id) { throw DocumentEngineError.unsupportedNativeInput }
        let count = group.columns.count
        switch columns {
        case .add(let at, let columnID, let paragraphID):
            let used = usedIDs()
            guard (0...count).contains(at), count < ColumnGroup.maxColumns, columnID != paragraphID,
                isUnused(columnID, in: used), isUnused(paragraphID, in: used)
            else { throw DocumentEngineError.unsupportedNativeInput }
            // The normalised widths must stay positive and finite, or the group
            // turns unfamiliar and the document unsaveable (PR12b review: 1e308s
            // sum to infinity and divide to 0).
            let widths = group.columns.map { $0.width ?? 1 }
            let average = widths.reduce(0, +) / Double(widths.count)
            guard average.isFinite, average > 0,
                average >= 0.99 && average <= 1.01 || widths.allSatisfy({ ($0 / average).isFinite && $0 / average > 0 })
            else { throw DocumentEngineError.unsupportedNativeInput }
        case .remove(let at):
            guard group.columns.indices.contains(at) else { throw DocumentEngineError.unsupportedNativeInput }
            // Its blocks go (and a dissolve moves the other column's): none may be locked.
            for column in count == 2 ? group.columns : [group.columns[at]] {
                for id in column.blockIDs { try requireEditableBlock(id) }
            }
        case .move(let from, let to):
            guard group.columns.indices.contains(from), group.columns.indices.contains(to), from != to else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            for id in group.columns[from].blockIDs { try requireEditableBlock(id) }
        case .resize(let left, let leftWidth, let rightWidth):
            guard group.columns.indices.contains(left), group.columns.indices.contains(left + 1),
                leftWidth.isFinite, rightWidth.isFinite, leftWidth >= BlockNoteColumnCommand.minimumWidth,
                rightWidth >= BlockNoteColumnCommand.minimumWidth
            else { throw DocumentEngineError.unsupportedNativeInput }
        }
        let item = entry.containerItem
        return (
            write: { try self.writer.applyColumns(columns, list: item, block: command.blockID) },
            caret: { EditorPosition(blockID: command.blockID, offset: 0, assoc: -1) }
        )
    }

    /// The slash menu's Columns items (PR12b, `insertColumnList`): the
    /// "/query" removed, then a group of `count` columns of one empty
    /// paragraph each: replacing the paragraph (taking its id) when nothing
    /// else is left in a root paragraph without children, else after it; from
    /// a column, after its group.
    private func prepareInsertColumns(_ command: NativeEditCommand, count: Int, ids: [String], removing: Range<Int>)
        throws -> PreparedCommand
    {
        let index = builder.index
        let (node, units) = try structuralTarget(command.blockID, allowLossy: .styled)
        guard Self.isInsertAnchor(node, units: units, removing: removing), let entry = index.entries[command.blockID],
            (2...3).contains(count),
            Self.isBoundary(removing.lowerBound, in: units), Self.isBoundary(removing.upperBound, in: units),
            Set(ids).count == ids.count, ids.allSatisfy({ [used = usedIDs()] in isUnused($0, in: used) })
        else { throw DocumentEngineError.unsupportedNativeInput }
        let anchor: (item: YItem, group: YType)
        let replacing: Bool
        if index.columnOf[command.blockID] != nil {
            // From a column: after its group, at the root.
            var group: YType? = entry.group
            while let current = group, current.typeRef != .xmlElement(nodeName: "column") {
                group = current.item?.parentType?.item?.parentType
            }
            guard let listItem = group?.item?.parentType?.item, let outer = listItem.parentType else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            anchor = (listItem, outer)
            replacing = false
        } else {
            // A group below the root has no shadow: root blocks only.
            guard entry.depth == 0 else { throw DocumentEngineError.unsupportedNativeInput }
            anchor = (entry.containerItem, entry.group)
            replacing = node == "paragraph" && units.count == removing.count && entry.nestedGroup == nil
        }
        // One id spare: the group's, unused when it takes the paragraph's.
        guard ids.count == 2 * count + 1 else { throw DocumentEngineError.unsupportedNativeInput }
        let groupIDs = replacing ? Array(ids.dropFirst()) : ids
        let item = entry.containerItem
        return (
            write: {
                try self.writer.transaction { _ in
                    if !removing.isEmpty, !replacing {
                        try self.writer.replaceText(
                            in: try self.writer.indexedTarget(item, id: command.blockID), range: removing, with: "")
                    }
                    try self.writer.insertColumnList(
                        after: anchor.item, in: anchor.group, replacing: replacing, ids: groupIDs, columns: count)
                }
            },
            caret: { EditorPosition(blockID: command.blockID, offset: 0, assoc: -1) }
        )
    }

    /// The slash menu's media items (PR13a, `insertOrUpdateBlockForSlashMenu`):
    /// the "/query" removed, then an empty `node` block replacing the
    /// paragraph (its id kept) when nothing else is left, else after it; and
    /// an empty paragraph after the document's last root block when no later
    /// sibling takes text. Root or column-root paragraphs without children
    /// only: media below the root has no shadow.
    private func prepareInsertMedia(_ command: NativeEditCommand, node: String, ids: [String], removing: Range<Int>)
        throws -> PreparedCommand
    {
        let index = builder.index
        let (anchorNode, units) = try structuralTarget(command.blockID, allowLossy: .styled)
        guard Self.isInsertAnchor(anchorNode, units: units, removing: removing), MediaBlock.nodes.contains(node),
            let entry = index.entries[command.blockID],
            entry.depth == 0, entry.nestedGroup == nil, ids.count == 2, ids[0] != ids[1],
            Self.isBoundary(removing.lowerBound, in: units), Self.isBoundary(removing.upperBound, in: units),
            ids.allSatisfy({ [used = usedIDs()] in isUnused($0, in: used) })
        else { throw DocumentEngineError.unsupportedNativeInput }
        let replacing = anchorNode == "paragraph" && units.count == removing.count
        let item = entry.containerItem
        let group = entry.group
        let trailing = writer.needsTrailingParagraph(after: item, in: group)
        return (
            write: {
                try self.writer.transaction { _ in
                    if !removing.isEmpty, !replacing {
                        try self.writer.replaceText(
                            in: try self.writer.indexedTarget(item, id: command.blockID), range: removing, with: "")
                    }
                    try self.writer.insertMedia(
                        node, at: item, in: group, replacing: replacing, blockID: ids[0],
                        paragraphID: trailing ? ids[1] : nil)
                }
            },
            // The caret goes where the web's does: the next block taking text.
            caret: {
                let media = replacing ? command.blockID : ids[0]
                return self.mediaInsertCaret(after: media, trailingParagraphID: trailing ? ids[1] : nil)
            }
        )
    }

    /// Inserts 1..N empty media blocks at `command.blockID`'s enclosing
    /// depth-0 block in root `blockGroup` or an open column, optionally replacing
    /// an empty editable paragraph with item 0 and appending one trailing root
    /// paragraph when inserting at the end of `group`.
    private func prepareInsertMediaBatch(
        _ command: NativeEditCommand, nodes: [String], placement: MediaInsertPlacement, ids: [String],
        paragraphID: String?
    ) throws -> PreparedCommand {
        let index = builder.index
        guard index.isCanonical, !nodes.isEmpty, nodes.count == ids.count,
            !index.isTableParagraph(command.blockID), index.openSources[command.blockID] == nil,
            nodes.allSatisfy({ MediaBlock.nodes.contains($0) && MediaBlock.schemas[$0] != nil })
        else { throw DocumentEngineError.unsupportedNativeInput }

        let used = usedIDs()
        guard Set(ids).count == ids.count, ids.allSatisfy({ isUnused($0, in: used) }) else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        if let paragraphID {
            guard !ids.contains(paragraphID), isUnused(paragraphID, in: used) else {
                throw DocumentEngineError.unsupportedNativeInput
            }
        }

        guard var current = index.entries[command.blockID] else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        try requireEditableBlock(current.id)
        while current.depth > 0 {
            guard let parentID = current.parentID, let parent = index.entries[parentID] else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            try requireEditableBlock(parent.id)
            current = parent
        }
        guard current.depth == 0,
            index.position[current.id] != nil || index.columnOf[current.id] != nil
        else { throw DocumentEngineError.unsupportedNativeInput }

        let currentFidelity = builder.nativeSnapshot(current).block.fidelity
        let replacing =
            placement == .replaceOrAfter
            && current.id == command.blockID
            && current.nestedGroup == nil
            && current.isSimpleContainer
            && current.isProjectable
            && !currentFidelity.isOpaque && !currentFidelity.isLockedText
            && current.element?.typeRef == .xmlElement(nodeName: "paragraph")
            && !current.hasInlineObjects
            && (current.isSimpleText || current.element?.length == 0)
            && current.runs.allSatisfy { $0.text.isEmpty }

        let item = current.containerItem
        let group = current.group
        let trailing = placement != .before && writer.needsTrailingParagraph(after: item, in: group)
        let trailingParagraphID: String?
        if trailing {
            let candidate = paragraphID ?? newBlockID()
            guard !ids.contains(candidate), isUnused(candidate, in: used) else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            trailingParagraphID = candidate
        } else {
            trailingParagraphID = nil
        }

        let targetID = current.id
        let lastMediaID = (replacing && nodes.count == 1) ? targetID : ids[nodes.count - 1]
        return (
            write: {
                try self.writer.insertMediaBatch(
                    nodes, at: item, in: group, placement: placement, replacing: replacing, ids: ids,
                    paragraphID: trailingParagraphID)
            },
            caret: {
                self.mediaInsertCaret(after: lastMediaID, trailingParagraphID: trailingParagraphID)
            }
        )
    }

    /// Caret position after inserting media: the trailing root paragraph when
    /// one was created, else the end of the next non-contentless sibling in
    /// `list`, else `mediaID`.
    private func mediaInsertCaret(after mediaID: String, trailingParagraphID: String?) -> EditorPosition {
        if let trailingParagraphID {
            return EditorPosition(blockID: trailingParagraphID, offset: 0, assoc: -1)
        }
        let list = builder.index.list(of: mediaID)
        guard let at = builder.index.listPosition(of: mediaID) else {
            return EditorPosition(blockID: mediaID, offset: 0, assoc: -1)
        }
        let next =
            list[(at + 1)...].first { id in
                guard case .xmlElement(let name)? = self.builder.index.entries[id]?.element?.typeRef else {
                    return true
                }
                return !MediaBlock.contentless.contains(name)
            } ?? mediaID
        return EditorPosition(blockID: next, offset: textLength(next), assoc: -1)
    }

    private func prepareInsertSourceBlock(
        _ command: NativeEditCommand, node: String, newID: String, removing: Range<Int>
    ) throws -> PreparedCommand {
        let index = builder.index
        let (anchorNode, units) = try structuralTarget(command.blockID, allowLossy: .styled)
        guard Self.isInsertAnchor(anchorNode, units: units, removing: removing), SourceBlock.isSource(node),
            !newID.isEmpty, !newID.unicodeScalars.contains("\u{1}"), !newID.unicodeScalars.contains("\u{2}"),
            let entry = index.entries[command.blockID],
            removing.lowerBound <= removing.upperBound,
            Self.isBoundary(removing.lowerBound, in: units),
            Self.isBoundary(removing.upperBound, in: units),
            isUnused(newID, in: usedIDs())
        else { throw DocumentEngineError.unsupportedNativeInput }
        let replacing = anchorNode == "paragraph" && units.count == removing.count
        let item = entry.containerItem
        let group = entry.group
        let insertedID = replacing ? command.blockID : newID
        return (
            write: {
                try self.writer.transaction { _ in
                    if !removing.isEmpty, !replacing {
                        try self.writer.replaceText(
                            in: try self.writer.indexedTarget(item, id: command.blockID), range: removing, with: "")
                    }
                    try self.writer.insertSourceBlock(
                        node, at: item, in: group, replacing: replacing, blockID: insertedID)
                }
            },
            caret: { EditorPosition(blockID: insertedID, offset: 0, assoc: -1) }
        )
    }

    private func prepareInsertDivider(
        _ command: NativeEditCommand, ids: [String], removing: Range<Int>
    ) throws -> PreparedCommand {
        let index = builder.index
        let (anchorNode, units) = try structuralTarget(command.blockID, allowLossy: .styled)
        guard Self.isInsertAnchor(anchorNode, units: units, removing: removing),
            let entry = index.entries[command.blockID],
            ids.count == 2, ids[0] != ids[1],
            removing.lowerBound <= removing.upperBound,
            Self.isBoundary(removing.lowerBound, in: units),
            Self.isBoundary(removing.upperBound, in: units),
            ids.allSatisfy({ [used = usedIDs()] in isUnused($0, in: used) })
        else { throw DocumentEngineError.unsupportedNativeInput }
        let replacing = anchorNode == "paragraph" && units.count == removing.count
        let item = entry.containerItem
        let group = entry.group
        let trailing = writer.needsTrailingParagraph(after: item, in: group)
        let dividerID = replacing ? command.blockID : ids[0]
        return (
            write: {
                try self.writer.transaction { _ in
                    if !removing.isEmpty, !replacing {
                        try self.writer.replaceText(
                            in: try self.writer.indexedTarget(item, id: command.blockID), range: removing, with: "")
                    }
                    try self.writer.insertDivider(
                        at: item, in: group, replacing: replacing, blockID: ids[0],
                        paragraphID: trailing ? ids[1] : nil)
                }
            },
            caret: {
                if trailing {
                    return EditorPosition(blockID: ids[1], offset: 0, assoc: -1)
                }
                let list = self.builder.index.list(of: dividerID)
                guard let at = self.builder.index.listPosition(of: dividerID) else {
                    return EditorPosition(blockID: dividerID, offset: 0, assoc: -1)
                }
                let next =
                    list[(at + 1)...].first { id in
                        guard case .xmlElement(let name)? = self.builder.index.entries[id]?.element?.typeRef else {
                            return true
                        }
                        return !MediaBlock.contentless.contains(name)
                    } ?? dividerID
                return EditorPosition(blockID: next, offset: 0, assoc: -1)
            }
        )
    }

    /// The shape the slash menu's Table item inserts: BlockNote's own default table — three
    /// columns, two rows, the first a header row.
    static let insertTableShape = (rows: 2, columns: 3, headerRow: true)

    /// The slash menu's Table item: `removing` (the "/query") is cleared and the emptied paragraph
    /// becomes the table (its id kept), or a new table block goes after it. `ids` holds the table
    /// block's id and the trailing paragraph's, either of which may go unused.
    ///
    /// A table is a root-only block with no shadow below the root (like media), so it inserts at
    /// depth 0 only.
    private func prepareInsertTable(_ command: NativeEditCommand, ids: [String], removing: Range<Int>)
        throws -> PreparedCommand
    {
        let index = builder.index
        let (anchorNode, units) = try structuralTarget(command.blockID, allowLossy: .styled)
        guard Self.isInsertAnchor(anchorNode, units: units, removing: removing),
            let entry = index.entries[command.blockID], ids.count == 2,
            ids[0] != ids[1], entry.depth == 0, entry.nestedGroup == nil,
            removing.lowerBound <= removing.upperBound,
            Self.isBoundary(removing.lowerBound, in: units),
            Self.isBoundary(removing.upperBound, in: units),
            ids.allSatisfy({ [used = usedIDs()] in isUnused($0, in: used) })
        else { throw DocumentEngineError.unsupportedNativeInput }
        let replacing = anchorNode == "paragraph" && units.count == removing.count
        let item = entry.containerItem
        let group = entry.group
        let trailing = writer.needsTrailingParagraph(after: item, in: group)
        let tableID = replacing ? command.blockID : ids[0]
        let shape = Self.insertTableShape
        return (
            write: {
                try self.writer.transaction { _ in
                    if !removing.isEmpty, !replacing {
                        try self.writer.replaceText(
                            in: try self.writer.indexedTarget(item, id: command.blockID), range: removing, with: "")
                    }
                    try self.writer.insertTable(
                        at: item, in: group, replacing: replacing, blockID: tableID,
                        paragraphID: trailing ? ids[1] : nil, rows: shape.rows, columns: shape.columns,
                        headerRow: shape.headerRow)
                }
            },
            // The caret goes below the table, where the reader carries on.
            caret: { self.mediaInsertCaret(after: tableID, trailingParagraphID: trailing ? ids[1] : nil) }
        )
    }

    /// Where block `blockID` is now, wherever it sits (PR13b: the headless
    /// commit's check): its slot (node and stored url) and, for a block of a
    /// column group that is not open (review X6), that group and column, which
    /// must be opened before a command can address it. Nil only when no block
    /// of the document has that id; a block a `.mediaProps` would refuse for
    /// another reason (an unreadable prop) still answers, so its upload waits
    /// rather than drops.
    func mediaLocation(_ blockID: String) -> MediaLocation? {
        guard !isDetached else { return nil }
        if let entry = builder.index.entries[blockID] {
            // Indexed but not a simple container: found, not addressable (review F1b).
            return entry.element.map(MediaLocation.init(element:)) ?? .undecided
        }
        // Not indexed: a closed column group's block, or one past the index's depth. Walk the block
        // structure of the whole document (never inline content), so nil means absent.
        guard let root = doc.share[BlockNoteYjs.fragmentField] else { return nil }
        var search = MediaSearch(blockID: blockID)
        search.visit(root, column: nil, depth: 0, level: 0)
        return search.found ?? (search.wasCut ? .undecided : nil)
    }

    /// The fallback search of `mediaLocation` (review F1b): block structure only
    /// (`blockGroup`, `blockContainer`, `columnList`, `column`), block depth
    /// capped like the projection, a cut branch never stopping the rest.
    /// `level` counts every structural recursion (a crafted group in a group, or
    /// a column group in a column, included), capped by `maxLevel`: past it the
    /// branch is cut, so the answer is undecided, never a stack overflow on the
    /// replica actor and never absent.
    private struct MediaSearch {
        /// Every structural step a real document needs for `maxDepth` block
        /// levels (container, group, column group, column) and room to spare.
        static let maxLevel = NativeBlockProjection.maxDepth * 4
        let blockID: String
        var found: MediaLocation?
        var wasCut = false

        /// `type`'s structural children: groups and containers (and column groups and columns).
        mutating func visit(_ type: YType, column: MediaLocation.Column?, depth: Int, level: Int) {
            guard level < Self.maxLevel else {
                wasCut = true
                return
            }
            for item in YBlockProjection.children(of: type, includeFormats: false) {
                guard found == nil else { return }
                guard case .type(let child) = item.content, case .xmlElement(let name)? = child.typeRef else {
                    continue
                }
                switch name {
                case "blockGroup":
                    visit(child, column: column, depth: depth, level: level + 1)
                case "blockContainer":
                    container(child, column: column, depth: depth, level: level + 1)
                case "columnList":
                    columns(child, depth: depth, level: level + 1)
                default:
                    continue
                }
            }
        }

        private mutating func columns(_ list: YType, depth: Int, level: Int) {
            guard level < Self.maxLevel else {
                wasCut = true
                return
            }
            for columnItem in YBlockProjection.children(of: list, includeFormats: false) {
                guard found == nil, case .type(let columnType) = columnItem.content,
                    columnType.typeRef == .xmlElement(nodeName: "column")
                else { continue }
                // A column without a readable id still holds blocks: found there, they answer undecided.
                let place = BlockIndex.blockID(of: list).flatMap { group in
                    BlockIndex.blockID(of: columnType).map { MediaLocation.Column(group: group, id: $0) }
                }
                visit(
                    columnType, column: place ?? MediaLocation.Column(group: "", id: ""), depth: depth, level: level + 1
                )
            }
        }

        private mutating func container(_ container: YType, column: MediaLocation.Column?, depth: Int, level: Int) {
            if BlockIndex.blockID(of: container) == blockID {
                // Found: addressable only as a simple container inside a column with ids, within the
                // projection's depth; anything else is undecided, never gone.
                guard let column, !column.group.isEmpty, !column.id.isEmpty, depth < NativeBlockProjection.maxDepth,
                    case .type(let element)? = YBlockProjection.children(of: container, includeFormats: false)
                        .first?.content,
                    case .xmlElement(let name)? = element.typeRef, name != "blockGroup"
                else {
                    found = .undecided
                    return
                }
                var location = MediaLocation(element: element)
                location.column = column
                found = location
                return
            }
            for item in YBlockProjection.children(of: container, includeFormats: false) {
                guard found == nil, case .type(let child) = item.content,
                    child.typeRef == .xmlElement(nodeName: "blockGroup")
                        || child.typeRef == .xmlElement(nodeName: "columnList")
                else { continue }
                guard depth + 1 < NativeBlockProjection.maxDepth else {
                    wasCut = true
                    continue
                }
                if child.typeRef == .xmlElement(nodeName: "columnList") {
                    columns(child, depth: depth + 1, level: level + 1)
                } else {
                    visit(child, column: column, depth: depth + 1, level: level + 1)
                }
            }
        }
    }

    /// A media block's props (PR13a), validated per kind before arming;
    /// `expecting` (an upload's slot) refuses a block whose kind or url changed.
    private func prepareMediaProps(_ command: NativeEditCommand, props: [ProjectedProp], expecting: MediaBlock.Slot?)
        throws -> PreparedCommand
    {
        let index = builder.index
        guard index.isCanonical, let entry = index.entries[command.blockID], !index.isTableParagraph(command.blockID),
            !builder.nativeSnapshot(entry).block.fidelity.isOpaque, let element = entry.element,
            case .xmlElement(let node)? = element.typeRef, MediaBlock.nodes.contains(node),
            !props.isEmpty, Set(props.map(\.key)).count == props.count,
            props.allSatisfy({ MediaBlock.isValidEdit($0, on: node) }),
            let stored = YBlockProjection.props(of: element)
        else { throw DocumentEngineError.unsupportedNativeInput }
        if let expecting, expecting != MediaBlock.Slot(node: node, url: MediaBlock.string("url", in: stored)) {
            throw DocumentEngineError.unsupportedNativeInput
        }
        let item = entry.containerItem
        return (
            write: {
                try self.writer.setMediaProps(
                    in: try self.writer.mediaTarget(item, id: command.blockID),
                    props: props.map { ($0.key, $0.value) })
            },
            caret: { EditorPosition(blockID: command.blockID, offset: 0, assoc: -1) }
        )
    }

    /// An id no block, column or group of the replica uses.
    private func isUnused(_ id: String, in used: Set<String>) -> Bool {
        !id.isEmpty && builder.index.entries[id] == nil && !used.contains(id)
    }

    /// Times the replica's ids were collected: a test seam for one walk per
    /// command, never one per new id (PR12b review: a 2,000-block Duplicate).
    private(set) var idCollections = 0

    /// Every block, group and column id of the replica, in one walk.
    private func usedIDs() -> Set<String> {
        idCollections += 1
        var ids: Set<String> = []
        guard let root = doc.share[BlockNoteYjs.fragmentField] else { return ids }
        var stack = [root]
        while let type = stack.popLast() {
            for item in YBlockProjection.children(of: type, includeFormats: false) {
                guard case .type(let child) = item.content, case .xmlElement(let node)? = child.typeRef,
                    ["blockGroup", "blockContainer", "columnList", "column"].contains(node)
                else { continue }
                if node != "blockGroup", let id = BlockIndex.blockID(of: child) { ids.insert(id) }
                stack.append(child)
            }
        }
        return ids
    }

    private func resetOnBackspaceOrEnter(_ blockID: String, node: String) throws -> Data {
        guard node == "heading", isToggle(blockID) else {
            return try writer.setBlockType(block: blockID, to: "paragraph")
        }
        guard let item = builder.index.entries[blockID]?.containerItem else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        return try writer.setBlockProps(
            in: try writer.indexedTarget(item, id: blockID), props: [("isToggleable", .bool(false))])
    }

    /// A toggle list item or toggle heading (PR06b), by its stored props.
    private func isToggle(_ blockID: String) -> Bool {
        guard let element = builder.index.entries[blockID]?.element, case .xmlElement(let node)? = element.typeRef,
            let props = YBlockProjection.props(of: element)
        else { return false }
        return BlockNoteWriter.isToggle(node: node, props: props.map { ($0.key, $0.value) })
    }

    /// `liftListItem` for a nested block, validated: its parent is unlocked,
    /// and it, its children and the siblings after it (which become its
    /// children) are all readable and unlocked, so the clone loses nothing.
    private func lift(_ blockID: String) throws -> () throws -> Data {
        guard let entry = builder.index.entries[blockID], entry.depth > 0, let parentID = entry.parentID else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        // A locked text block never moves, in or out.
        guard !isLocked(blockID) else { throw DocumentEngineError.unsupportedNativeInput }
        try requireEditableBlock(parentID)
        _ = try requireMovable(blockID, including: { $0 >= entry.depth })
        let item = entry.containerItem
        return { try self.writer.liftListItem(in: try self.writer.indexedTarget(item, id: blockID)) }
    }

    /// Return in an empty block: BlockNote outdents a nested one unless its
    /// parent keeps empty children (an open toggle's `emptyChildEnter` is
    /// "stay", so a new child follows; a closed one's is "outdent").
    private func outdentsOnEmptyReturn(_ blockID: String, open: Set<String>) throws -> Bool {
        guard let parentID = builder.index.entries[blockID]?.parentID else { return false }
        return !isToggle(parentID) || !open.contains(parentID)
    }

    /// A split or join copies the block's children into another container:
    /// each must be readable and unlocked.
    private func requireMovableChildren(_ blockID: String) throws {
        guard let entry = builder.index.entries[blockID], entry.nestedGroup != nil else { return }
        _ = try requireMovable(blockID, including: { $0 > entry.depth })
    }

    /// Validates every block a clone-and-delete moves: `blockID` and the
    /// blocks after it in preorder whose depth `including` accepts (stopping
    /// at the first it does not). Each must be unlocked and not opaque, so its
    /// copy is a proven lossless one. Returns the deepest depth after the move
    /// would add one level (the caller's bound).
    private func requireMovable(
        _ blockID: String, including: (Int) -> Bool, allowLockedText: Bool = false
    ) throws -> Int {
        let index = builder.index
        let list = index.list(of: blockID)
        guard let start = index.listPosition(of: blockID), let depth = index.entries[blockID]?.depth else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        var deepest = depth + 1
        var position = start
        repeat {
            guard let entry = index.entries[list[position]] else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            let fidelity = builder.nativeSnapshot(entry).block.fidelity
            guard
                // A column group moves as a whole only in PR12b.
                !index.isColumnGroup(entry.id),
                !fidelity.isOpaque,
                allowLockedText || !fidelity.isLockedText
            else { throw DocumentEngineError.unsupportedNativeInput }
            try requireEditableBlock(entry.id)
            deepest = max(deepest, entry.depth + 1)
            position += 1
        } while position < list.count && including(index.entries[list[position]]?.depth ?? -1)
        return deepest
    }

    // MARK: - Block commands (PR06d)

    /// Move, duplicate, delete, insert and lossless paste for a block and its
    /// subtree, each validated before arming. A move or duplicate needs every
    /// block of the subtree readable and unlocked (`requireMovable`): the
    /// clone is a proven lossless copy. Delete (and copy, `subtreePayload`)
    /// needs a proven lossless representation instead
    /// (`BlockNoteSubtreePayload.validate`), so an opaque block that is plain
    /// BlockNote XML can be copied or deleted but never moved; anything else
    /// is refused. Moves copy every raw value and delete the original, so a
    /// peer's concurrent edit inside the moved block lands in the deleted
    /// original (as with `sinkListItem`); identity is not preserved.
    private func prepareBlockCommand(_ command: NativeEditCommand) throws -> PreparedCommand {
        if case .insertSubtrees(let payload, let replacing) = command.kind, let replacing {
            return try preparePasteSubtrees(command, payload: payload, replacing: replacing)
        }
        let index = builder.index
        let id = command.blockID
        let order = index.list(of: id)
        // A column group's own move and duplicate are PR12b's (`requireMovable`
        // refuses it; delete and copy have no lossless payload for it).
        guard index.isCanonical, let entry = index.entries[id],
            let position = index.listPosition(of: id),
            let siblings = index.groupOrder[ObjectIdentifier(entry.group)], let at = siblings.firstIndex(of: id)
        else { throw DocumentEngineError.unsupportedNativeInput }
        let writer = self.writer
        let item = entry.containerItem
        // The preorder position just past the block's subtree.
        var end = position + 1
        while end < order.count, (index.entries[order[end]]?.depth ?? -1) > entry.depth { end += 1 }
        func start(_ id: String) -> EditorPosition { EditorPosition(blockID: id, offset: 0, assoc: -1) }
        func isFresh(_ ids: [String]) -> Bool {
            Set(ids).count == ids.count && ids.allSatisfy { !$0.isEmpty && index.entries[$0] == nil }
        }
        func finishSubtreeMove(
            toDepth destinationDepth: Int, deepest: Int, perform: @escaping () throws -> Data
        ) throws -> PreparedCommand {
            guard destinationDepth + deepest - entry.depth <= BlockNoteWriter.maxNestingDepth,
                destinationDepth == 0 || !movesTable(id, including: { $0 > entry.depth })
            else { throw DocumentEngineError.unsupportedNativeInput }
            let offset = try caretOffset(in: id)
            return (perform, { EditorPosition(blockID: id, offset: offset, assoc: -1) })
        }
        switch command.kind {
        case .moveUp, .moveDown:
            // BlockNote's `getMovePlacement`: past a sibling with children
            // into its nearest child, past the group's end out beside the parent.
            // A locked text block never moves.
            guard !isLocked(id) else { throw DocumentEngineError.unsupportedNativeInput }
            let up = command.kind == .moveUp
            // Next to or out of a column group (PR12b): the web's `getInsertionPos`.
            if let move = try crossing(id, up: up) {
                let offset = try caretOffset(in: id)
                return (move, { EditorPosition(blockID: id, offset: offset, assoc: -1) })
            }
            let neighbour = up ? (at > 0 ? siblings[at - 1] : nil) : (at + 1 < siblings.count ? siblings[at + 1] : nil)
            // The group itself moves among plain root blocks only (a group
            // never nests: no shadow, and never inside a column).
            if index.isColumnGroup(id) {
                guard entry.depth == 0, let neighbour, let next = index.entries[neighbour],
                    !index.isColumnGroup(neighbour),
                    next.nestedGroup == nil
                else { throw DocumentEngineError.unsupportedNativeInput }
                let left = up ? next.containerItem.left : next.containerItem
                return ({ try writer.moveBlock(item, id: id, into: entry.group, after: left) }, { start(id) })
            }
            let deepest = try requireMovable(id, including: { $0 > entry.depth }) - 1
            let destination: (group: YType, left: YItem?, depth: Int)
            if let neighbour, let next = index.entries[neighbour] {
                if let nested = next.nestedGroup, let kids = index.groupOrder[ObjectIdentifier(nested)],
                    let last = kids.last.flatMap({ index.entries[$0] }), !kids.isEmpty
                {
                    try requireEditableBlock(neighbour)
                    destination = (nested, up ? last.containerItem : nil, next.depth + 1)
                } else {
                    destination = (entry.group, up ? next.containerItem.left : next.containerItem, entry.depth)
                }
            } else if let parentID = entry.parentID, let parent = index.entries[parentID] {
                try requireEditableBlock(parentID)
                destination = (parent.group, up ? parent.containerItem.left : parent.containerItem, parent.depth)
            } else {
                // The document's first or last root block: BlockNote does nothing.
                throw DocumentEngineError.unsupportedNativeInput
            }
            return try finishSubtreeMove(toDepth: destination.depth, deepest: deepest) {
                try writer.moveBlock(item, id: id, into: destination.group, after: destination.left)
            }
        case .moveBlock(let destination):
            let targetID = destination.referenceBlockID
            guard !isLocked(id),
                !index.isTableParagraph(id), !index.isSourceText(id),
                !index.isTableParagraph(targetID), !index.isSourceText(targetID),
                let target = index.entries[targetID],
                index.sameList(id, targetID),
                let targetPosition = index.listPosition(of: targetID),
                !(position..<end).contains(targetPosition)
            else { throw DocumentEngineError.unsupportedNativeInput }
            switch destination {
            case .before:
                if target.group === entry.group, at + 1 < siblings.count, siblings[at + 1] == targetID {
                    throw DocumentEngineError.unsupportedNativeInput
                }
            case .after:
                if target.group === entry.group, at > 0, siblings[at - 1] == targetID {
                    throw DocumentEngineError.unsupportedNativeInput
                }
            case .firstChild:
                if entry.parentID == targetID, at == 0 {
                    throw DocumentEngineError.unsupportedNativeInput
                }
            }
            if index.isColumnGroup(id) {
                guard entry.depth == 0, index.columnOf[id] == nil,
                    !builder.nativeSnapshot(entry).block.fidelity.isOpaque,
                    target.depth == 0
                else { throw DocumentEngineError.unsupportedNativeInput }
                let left: YItem?
                switch destination {
                case .before: left = target.containerItem.left
                case .after: left = target.containerItem
                case .firstChild: throw DocumentEngineError.unsupportedNativeInput
                }
                return ({ try writer.moveBlock(item, id: id, into: target.group, after: left) }, { start(id) })
            }
            let deepest = try requireMovable(id, including: { $0 > entry.depth }) - 1
            switch destination {
            case .before, .after:
                if let parentID = target.parentID {
                    try requireEditableBlock(parentID)
                    if target.group !== entry.group {
                        guard !isTable(parentID), !index.isColumnGroup(parentID) else {
                            throw DocumentEngineError.unsupportedNativeInput
                        }
                    }
                }
                let left = destination == .before(targetID) ? target.containerItem.left : target.containerItem
                return try finishSubtreeMove(toDepth: target.depth, deepest: deepest) {
                    try writer.moveBlock(item, id: id, into: target.group, after: left)
                }
            case .firstChild:
                let targetFidelity = builder.nativeSnapshot(target).block.fidelity
                guard !index.isColumnGroup(targetID), target.isSimpleContainer,
                    !targetFidelity.isOpaque, !targetFidelity.isLockedText,
                    !isTable(targetID)
                else { throw DocumentEngineError.unsupportedNativeInput }
                try requireEditableBlock(targetID)
                return try finishSubtreeMove(toDepth: target.depth + 1, deepest: deepest) {
                    try writer.moveBlockAsFirstChild(item, id: id, into: target.container, parentID: targetID)
                }
            }
        case .duplicate(var newIDs):
            let isGroup = index.isColumnGroup(id)
            if isGroup {
                // A whole familiar, modeled group (PR12b); its ids are the engine's own.
                guard !builder.nativeSnapshot(entry).block.fidelity.isOpaque else {
                    throw DocumentEngineError.unsupportedNativeInput
                }
            } else {
                _ = try requireMovable(id, including: { $0 > entry.depth }, allowLockedText: true)
            }
            let copy = try writer.snapshot(entry.container, block: id, depth: 0)
            _ = try BlockNoteSubtreePayload.validate([copy])
            if isGroup { newIDs = (0..<copy.idCount).map { _ in newBlockID() } }
            let used = usedIDs()
            guard newIDs.count == copy.idCount, isFresh(newIDs), newIDs.allSatisfy({ isUnused($0, in: used) }) else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            var ids = newIDs[...]
            let duplicate = try copy.replacingIDs(&ids)
            let offset = try caretOffset(in: id)
            return (
                { try writer.insertBlocks([duplicate], into: entry.group, after: item) },
                { EditorPosition(blockID: id, offset: offset, assoc: -1) }
            )
        case .deleteBlock:
            // The document keeps one block.
            guard entry.depth > 0 || siblings.count > 1 else { throw DocumentEngineError.unsupportedNativeInput }
            for p in position..<end { try requireEditableBlock(order[p]) }
            // The payload check refuses an unknown node, so a locked card (a leaf
            // block of an unknown type, `NativeBlockProjection.typability`) can
            // never be deleted — exactly the availability the block menu offers.
            _ = try BlockNoteSubtreePayload.validate([try writer.snapshot(entry.container, block: id, depth: 0)])
            let next = end < order.count ? order[end] : nil
            let previous = position > 0 ? order[position - 1] : nil
            return (
                { try writer.deleteBlock(item, id: id) },
                {
                    next.map(start)
                        ?? EditorPosition(blockID: previous ?? id, offset: self.textLength(previous ?? id), assoc: -1)
                }
            )
        case .insertBlock(let newID, let before):
            guard isFresh([newID]) else { throw DocumentEngineError.unsupportedNativeInput }
            let paragraph = BlockNoteWriter.Copy.element(
                "blockContainer", [("id", .string(newID))],
                [.element("paragraph", writer.schemas["paragraph"] ?? [], [])])
            let left = before ? item.left : item
            return ({ try writer.insertBlocks([paragraph], into: entry.group, after: left) }, { start(newID) })
        case .insertSubtrees(let payload, _):
            // The payload is untrusted (any app's pasteboard): decoded, bounded
            // and validated here, and every container gets a fresh id.
            let copies = try BlockNoteSubtreePayload.splittingProseHardBreaks(
                BlockNoteSubtreePayload.validatingPastable(BlockNoteSubtreePayload.decode(payload)))
            let shape = try BlockNoteSubtreePayload.validate(copies)
            let newIDs = (0..<shape.blocks).map { _ in UUID().uuidString }
            // A pasted group (PR12b) lands at the root only: never in a column or a block's children.
            let pastesGroup = copies.contains { if case .element("columnList", _, _) = $0 { true } else { false } }
            guard let last = newIDs.last, isFresh(newIDs),
                entry.depth + shape.depth <= BlockNoteWriter.maxNestingDepth,
                !Self.nestsTable(copies, depth: entry.depth),
                !pastesGroup || (entry.depth == 0 && index.columnOf[id] == nil)
            else { throw DocumentEngineError.unsupportedNativeInput }
            var ids = newIDs[...]
            let fresh = try copies.map { try $0.replacingIDs(&ids) }
            // ProseMirror's paste into an empty textblock replaces it. A locked
            // card or locked-text `.lossy` block is never replaced: its content
            // and props must survive.
            let targetFidelity = builder.nativeSnapshot(entry).block.fidelity
            let replaces =
                entry.nestedGroup == nil && entry.isSimpleContainer
                && entry.element?.typeRef == .xmlElement(nodeName: "paragraph")
                && (entry.isSimpleText || entry.element?.length == 0) && entry.runs.allSatisfy { $0.text.isEmpty }
                && !targetFidelity.isOpaque && !targetFidelity.isLockedText
            return (
                { try writer.insertBlocks(fresh, into: entry.group, after: item, replacing: replaces ? item : nil) },
                { EditorPosition(blockID: last, offset: self.textLength(last), assoc: -1) }
            )
        default:
            throw DocumentEngineError.unsupportedNativeInput
        }
    }

    /// Context-aware block paste replacing `range` in one transaction:
    /// - source editors (`mathBlock`, `diagram`, inline `math`): refused (plain text only via `replaceText`);
    /// - single table cell paragraph: flattened into inline runs + `hardBreak` keeping supported marks;
    /// - single `codeBlock`: flattened into unmarked plain text;
    /// - prose blocks: ProseMirror-style slice merge (`BlockNoteWriter.replaceRangeWithBlocks`).
    private func preparePasteSubtrees(
        _ command: NativeEditCommand, payload: Data, replacing range: NativePasteRange
    ) throws -> PreparedCommand {
        let index = builder.index
        guard index.isCanonical, !index.isSourceText(command.blockID),
            let entry = index.entries[command.blockID]
        else { throw DocumentEngineError.unsupportedNativeInput }

        let copies = try BlockNoteSubtreePayload.validatingPastable(BlockNoteSubtreePayload.decode(payload))
        _ = try BlockNoteSubtreePayload.validate(copies)
        guard Self.payloadUTF16Count(of: copies) <= NativeClipboard.maxPasteUTF16 else {
            throw BlockNoteSubtreePayload.Error.tooLarge
        }

        // Single table cell: flatten blocks into inline runs + hard breaks keeping supported marks.
        if isCellText(entry) {
            guard entry.isProjectable, range.endBlockID == command.blockID else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            let units = textUnits(entry)
            guard Self.isBoundary(range.startOffset, in: units),
                Self.isBoundary(range.endOffset, in: units),
                range.startOffset <= range.endOffset
            else { throw DocumentEngineError.unsupportedNativeInput }
            let flattened = try BlockNoteWriter.flattenForTableCell(copies)
            guard range.startOffset < range.endOffset || !flattened.isEmpty else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            let target = try textTarget(entry)
            let insertedCount = Self.utf16Count(of: flattened)
            return (
                write: {
                    try self.writer.replaceRangeWithCopies(
                        in: target, range: range.startOffset..<range.endOffset, copies: flattened)
                },
                caret: {
                    EditorPosition(blockID: command.blockID, offset: range.startOffset + insertedCount, assoc: -1)
                }
            )
        }

        // Single code block: flatten blocks into plain unmarked text.
        if entry.element?.typeRef == .xmlElement(nodeName: "codeBlock"),
            range.endBlockID == command.blockID
        {
            let (_, units) = try structuralTarget(command.blockID, allowCode: true, allowLossy: .any)
            guard Self.isBoundary(range.startOffset, in: units),
                Self.isBoundary(range.endOffset, in: units),
                range.startOffset <= range.endOffset
            else { throw DocumentEngineError.unsupportedNativeInput }
            let plain = BlockNoteWriter.plainText(ofBlocks: copies)
            guard !NativeClipboard.isTooLarge(plain) else {
                throw BlockNoteSubtreePayload.Error.tooLarge
            }
            guard range.startOffset < range.endOffset || !plain.isEmpty else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            let target = try textTarget(entry)
            return (
                write: {
                    try self.writer.replaceText(
                        in: target, range: range.startOffset..<range.endOffset, with: plain, marks: [:])
                },
                caret: {
                    EditorPosition(blockID: command.blockID, offset: range.startOffset + plain.utf16.count, assoc: -1)
                }
            )
        }

        // Prose block(s): ProseMirror-style slice merge in one transaction.
        let proseCopies = try BlockNoteSubtreePayload.splittingProseHardBreaks(copies)
        let proseShape = try BlockNoteSubtreePayload.validate(proseCopies)
        let same = range.endBlockID == command.blockID
        let singleTextblock =
            proseCopies.count == 1 && BlockNoteWriter.isMergeableTextblock(proseCopies[0])
            && BlockNoteWriter.nestedGroupOfContainer(proseCopies[0]) == nil
        let startAllowance: LossyAllowance = !same ? .none : (singleTextblock ? .any : .styled)
        let (startNode, startUnits) = try structuralTarget(
            command.blockID, allowCode: false, allowLossy: startAllowance)
        let list = index.list(of: command.blockID)
        guard index.sameList(command.blockID, range.endBlockID),
            let lower = index.listPosition(of: command.blockID),
            let upper = index.listPosition(of: range.endBlockID),
            lower <= upper,
            !isToggle(command.blockID)
        else { throw DocumentEngineError.unsupportedNativeInput }
        let group = entry.group
        var endUnits = startUnits
        for pos in stride(from: lower + 1, through: upper, by: 1) {
            guard index.entries[list[pos]]?.group === group else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            try requireEditableBlock(list[pos])
            endUnits = try structuralTarget(list[pos], allowCode: false, allowLossy: .none).units
            guard !isToggle(list[pos]) else { throw DocumentEngineError.unsupportedNativeInput }
        }
        guard Self.isBoundary(range.startOffset, in: startUnits),
            Self.isBoundary(range.endOffset, in: endUnits),
            !same || range.startOffset <= range.endOffset,
            let endEntry = index.entries[range.endBlockID]
        else { throw DocumentEngineError.unsupportedNativeInput }

        let targetFidelity = builder.nativeSnapshot(entry).block.fidelity
        let replaceStartWhenEmpty =
            startNode == "paragraph" && entry.nestedGroup == nil && !targetFidelity.isOpaque
            && !targetFidelity.isLockedText
        let replaceAll = replaceStartWhenEmpty && range.startOffset == 0 && range.endOffset == endUnits.count
        let isSingleInlineMerge = !replaceAll && singleTextblock
        guard same || endEntry.nestedGroup == nil, isSingleInlineMerge || entry.nestedGroup == nil else {
            throw DocumentEngineError.unsupportedNativeInput
        }

        let pastesGroup = proseCopies.contains { if case .element("columnList", _, _) = $0 { true } else { false } }
        guard entry.depth + proseShape.depth <= BlockNoteWriter.maxNestingDepth,
            !Self.nestsTable(proseCopies, depth: entry.depth),
            !pastesGroup || (entry.depth == 0 && index.columnOf[command.blockID] == nil)
        else { throw DocumentEngineError.unsupportedNativeInput }

        let used = usedIDs()
        let newIDs = (0..<proseShape.blocks).map { _ in newBlockID() }
        let trailingID = newBlockID()
        let allIDs = newIDs + [trailingID]
        guard Set(allIDs).count == allIDs.count, allIDs.allSatisfy({ isUnused($0, in: used) }) else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        var idSlice = newIDs[...]
        let fresh = try proseCopies.map { try $0.replacingIDs(&idSlice) }
        let firstItem = entry.containerItem
        let lastItem = endEntry.containerItem
        var outcome: (blockID: String, offset: Int?) = (command.blockID, range.startOffset)
        return (
            write: {
                let result = try self.writer.replaceRangeWithBlocks(
                    from: try self.writer.indexedTarget(firstItem, id: command.blockID), at: range.startOffset,
                    to: try self.writer.indexedTarget(lastItem, id: range.endBlockID), at: range.endOffset,
                    blocks: fresh, replaceStartWhenEmpty: replaceStartWhenEmpty, trailingBlockID: trailingID)
                outcome = (result.caretBlockID, result.caretOffset)
                return result.update
            },
            caret: {
                EditorPosition(
                    blockID: outcome.blockID, offset: outcome.offset ?? self.textLength(outcome.blockID), assoc: -1)
            }
        )
    }

    /// The UTF-16 length of an indexed block's text (0 when it has none).
    private func textLength(_ blockID: String) -> Int {
        builder.index.entries[blockID]?.runs.reduce(0) { $0 + $1.text.utf16.count } ?? 0
    }

    /// Whether the block's whole subtree has a proven lossless representation
    /// (what Copy block needs), without encoding a payload.
    func hasLosslessCopy(_ blockID: String) -> Bool {
        guard !isDetached, !nativeWriteFailed, builder.index.isCanonical,
            let entry = builder.index.entries[blockID],
            let copy = try? writer.snapshot(entry.container, block: blockID, depth: 0)
        else { return false }
        return (try? BlockNoteSubtreePayload.validate([copy])) != nil
    }

    /// The lossless transfer payload for these blocks' whole subtrees
    /// (`BlockNoteSubtreePayload`), or nil when any has no proven lossless
    /// representation. Reads only.
    func subtreePayload(_ blockIDs: [String]) -> Data? {
        guard !isDetached, !nativeWriteFailed, builder.index.isCanonical, !blockIDs.isEmpty else { return nil }
        return try? BlockNoteSubtreePayload.encode(
            blockIDs.map { id in
                guard let entry = builder.index.entries[id] else { throw DocumentEngineError.unsupportedNativeInput }
                return try writer.snapshot(entry.container, block: id, depth: 0)
            })
    }

    /// The lossless inline-slice transfer payload (`BlockNoteInlinePayload`)
    /// for a partial selection covering one or more inline objects, or nil
    /// when any slice is unprojectable, opaque, or out of bounds. Reads only.
    func inlinePayload(_ slices: [ReplicaInlineSlice]) -> Data? {
        guard !isDetached, !nativeWriteFailed, builder.index.isCanonical, !slices.isEmpty else { return nil }
        return try? BlockNoteInlinePayload.encode(
            slices.map { slice in
                guard let entry = builder.index.entries[slice.blockID],
                    entry.isProjectable,
                    !builder.nativeSnapshot(entry).block.fidelity.isOpaque,
                    entry.isSimpleContainer || isCellText(entry),
                    !slice.range.isEmpty || slices.count > 1
                else { throw DocumentEngineError.unsupportedNativeInput }
                let target = try textTarget(entry)
                let units = textUnits(entry)
                guard Self.isBoundary(slice.range.lowerBound, in: units),
                    Self.isBoundary(slice.range.upperBound, in: units),
                    slice.range.lowerBound <= slice.range.upperBound
                else { throw DocumentEngineError.unsupportedNativeInput }
                return try writer.inlineSnapshots(in: target, range: slice.range)
            })
    }

    /// The selection head's offset when it is in `blockID`, else 0. A tree
    /// move changes no text, so the caret keeps its offset in the clone.
    private func caretOffset(in blockID: String) throws -> Int {
        guard let head = try currentSelection()?.head, head.blockID == blockID else { return 0 }
        return head.offset
    }

    /// What the slash menu converts a paragraph into (a toggle heading is a
    /// heading with `isToggleable`). Divider and media wait for later slices.
    static let slashTypes: Set<String> = [
        "paragraph", "heading", "bulletListItem", "numberedListItem", "checkListItem", "quote", "codeBlock",
        "toggleListItem",
    ]

    /// Which `.lossy` blocks `structuralTarget` admits (PR03 / owner choice A1).
    private enum LossyAllowance {
        /// Modeled blocks only (e.g. merges).
        case none
        /// Modeled blocks and styled-only `.lossy` blocks (`textColor`,
        /// `backgroundColor`, `textAlignment`).
        case styled
        /// Any non-opaque block, including locked-text `.lossy` blocks.
        case any
    }

    private static func permits(_ fidelity: ProjectionFidelity, allowance: LossyAllowance) -> Bool {
        switch (fidelity, allowance) {
        case (.modeled, _): true
        case (.opaque, _): false
        case (.lossy, .any): true
        case (.lossy, .styled): fidelity.isStyledOnly
        case (.lossy, .none): false
        }
    }

    /// The `.lossy` tier a command's target block may occupy (PR03 / A1):
    /// text/marks/same-schema props/inline objects admit any non-opaque block;
    /// split, convert, indent/outdent and single-block multi-line range admit
    /// styled-only `.lossy` blocks; multi-block ranges require modeled blocks.
    private static func lossyAllowance(for kind: NativeEditCommand.Kind, blockID: String) -> LossyAllowance {
        switch kind {
        case .replace, .marks, .markShortcut, .props, .insertInlineObject, .insertInlineMath, .pasteInline:
            return .any
        case .range(let range):
            if range.endBlockID != blockID { return .none }
            return NativeRangeCommand.lines(of: range.replacement).count > 1 ? .styled : .any
        case .split, .blockType, .indent, .outdent, .join:
            return .styled
        default:
            return .none
        }
    }

    /// A prop a `.props` command may write on `node`, with BlockNote 0.56's
    /// value type. Anything else (an unknown key, another type's prop, a
    /// malformed value) would make the block lossy, so it is refused.
    private static func isPropEdit(_ prop: ProjectedProp, on node: String) -> Bool {
        switch (node, prop.key, prop.value) {
        case ("checkListItem", "checked", .bool): return true
        // `undefined` is BlockNote's unset start: the list counts from 1.
        case ("numberedListItem", "start", .undefined): return true
        case ("numberedListItem", "start", .int(let start)): return (1...999_999).contains(start)
        case ("heading", "level", .int(let level)): return (1...6).contains(level)
        case ("heading", "isToggleable", .bool): return true
        case ("codeBlock", "language", .string(let language)):
            return isValidCodeBlockLanguage(language)
        case ("callout", "emoji", .string(let emoji)):
            return emoji.count == 1 && emoji.unicodeScalars.count <= 16
                && emoji.unicodeScalars.contains { $0.properties.isEmoji && $0.value > 0x7f }
        default: return false
        }
    }

    /// A mark a command may write: a key and either "null" (removal) or a JSON
    /// object, with a readable href for a link. Anything else would make the
    /// block unprojectable after the write.
    private static func isMarkValue(_ mark: TextMark) -> Bool {
        guard !mark.key.isEmpty else { return false }
        if mark.valueJSON == "null" { return true }
        if mark.key == "link" { return YBlockProjection.linkHref(from: mark.valueJSON) != nil }
        return mark.valueJSON.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            is [String: Any]
    }

    /// A UTF-16 offset in `units` that does not split a surrogate pair.
    private static func isBoundary(_ offset: Int, in units: [UInt16]) -> Bool {
        guard offset >= 0, offset <= units.count else { return false }
        return offset == 0 || offset == units.count
            || !(0xd800...0xdbff).contains(units[offset - 1]) || !(0xdc00...0xdfff).contains(units[offset])
    }

    /// Whether an insert may take this block as its anchor. The slash menu's always has its "/query"
    /// paragraph; the style menu's caret can be in any prose block, which then keeps its place and
    /// text: only an emptied paragraph is ever replaced.
    private static func isInsertAnchor(_ node: String, units: [UInt16], removing: Range<Int>) -> Bool {
        node == "paragraph" || (removing.isEmpty && slashTypes.contains(node))
    }

    /// A block a structural command may address: a writable simple text, or an
    /// empty text-capable element the writer gives an XmlText on first insert,
    /// at any depth. Inline nodes, opaque/scrubbed content and code stay refused.
    /// `allowLossy` gates `.lossy` blocks by tier (PR03 / A1).
    private func structuralTarget(
        _ blockID: String, allowCode: Bool = false, allowLossy: LossyAllowance = .none
    ) throws -> (node: String, units: [UInt16]) {
        guard builder.index.isCanonical, let entry = builder.index.entries[blockID],
            entry.isProjectable,
            Self.permits(builder.nativeSnapshot(entry).block.fidelity, allowance: allowLossy),
            entry.isSimpleContainer, let element = entry.element,
            case .xmlElement(let node)? = element.typeRef,
            writer.schemas[node] != nil, allowCode || node != "codeBlock",
            entry.isSimpleText || entry.hasInlineObjects || element.length == 0
        else { throw DocumentEngineError.unsupportedNativeInput }
        let units = entry.runs.flatMap { Array($0.text.utf16) }
        guard
            entry.textType.map({ $0.length == UInt(units.count) })
                ?? (entry.hasInlineObjects ? !units.isEmpty : units.isEmpty)
        else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        return (node, units)
    }

    /// The owner applies remote bytes; the engine only holds delivery until
    /// their journal entry is durable. One accepted update advances the shared
    /// revision even when Yjs replay is an idempotent no-op.
    ///
    /// Remote data is accepted **during** a composition: the composing block's
    /// changes are deferred by the queue and every other block's patch is
    /// buffered by the surface until reconciliation. Only local commands are
    /// refused while text is marked.
    func durablyIntegrateRemote(
        update: Data, apply: () throws -> Void, persist: (UInt64) throws -> Void
    ) throws {
        try requireCompositionBoundary()
        guard nativeCommand == nil, !holdingDurableRemote, !isFlushing, revision < UInt64.max else {
            throw DocumentEngineError.insideTransaction
        }
        holdingDurableRemote = true
        do {
            unconfirmedNativeUpdate = update
            try apply()
            try persist(revision)
            revision += 1
            holdingDurableRemote = false
            unconfirmedNativeUpdate = nil
            flush()
        } catch {
            holdingDurableRemote = false
            nativeWriteFailed = true
            buffered = []
            throw error
        }
    }

    /// Replaces a block-relative UTF-16 range. `marks` is the complete mark set
    /// the replacement carries, or `nil` to inherit the marks at the range.
    @discardableResult
    func replaceText(block: String, range: Range<Int>, with text: String, marks: [TextMark]? = nil) throws -> Data {
        try requireTextBlock(block)
        guard builder.index.isCanonical, let entry = builder.index.entries[block] else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        if isSourceText(entry) {
            guard let element = entry.element, case .xmlElement(let node)? = element.typeRef else {
                throw DocumentEngineError.unsupportedNativeInput
            }
            try validateSourceReplacement(entry, node: node, range: range, with: text, marks: marks)
            return try writer.replaceSourceText(
                in: element, range: range, with: text,
                block: SourceTarget.ownerID(of: entry.id) ?? entry.id)
        }
        return try writer.replaceText(
            in: try textTarget(entry), range: range, with: text,
            marks: marks.map { YTextAttributes($0.map { ($0.key, $0.valueJSON) }) })
    }

    private func validateSourceReplacement(
        _ entry: BlockIndex.Entry, node: String, range: Range<Int>, with text: String, marks: [TextMark]? = nil
    ) throws {
        guard SourceBlock.isValidReplacement(text, node: node), marks?.isEmpty != false else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        let units = textUnits(entry)
        guard Self.validSurrogateBoundaries(units, range: range) else {
            throw DocumentEngineError.unsupportedNativeInput
        }
        let resultingLength = units.count - range.count + text.utf16.count
        guard resultingLength <= SourceBlock.maxEditableUTF16(for: node) else {
            throw DocumentEngineError.payloadTooLarge
        }
    }

    private static func validSurrogateBoundaries(_ units: [UInt16], range: Range<Int>) -> Bool {
        func validBoundary(_ offset: Int) -> Bool {
            guard offset >= 0, offset <= units.count else { return false }
            return offset == 0 || offset == units.count
                || !(0xd800...0xdbff).contains(units[offset - 1]) || !(0xdc00...0xdfff).contains(units[offset])
        }
        return validBoundary(range.lowerBound) && validBoundary(range.upperBound)
    }

    /// Applies marks over a block-relative range. A `"null"` value removes the
    /// mark, matching BlockNote's style commands.
    @discardableResult
    func formatRange(block: String, range: Range<Int>, marks: [TextMark]) throws -> Data {
        try requireTextBlock(block)
        return try writer.formatRange(
            block: block, range: range, attributes: YTextAttributes(marks.map { ($0.key, $0.valueJSON) }))
    }

    @discardableResult
    func splitBlock(block: String, at offset: Int, newID: String) throws -> Data {
        try requireUnlockedBlock(block)
        return try writer.splitBlock(block: block, at: offset, newID: newID)
    }

    @discardableResult
    func joinBlocks(block: String) throws -> Data {
        try requireModeledBlock(block)
        // The join appends to the previous sibling's last descendant and
        // deletes `block`: neither may be opaque or `.lossy` (styled or locked text).
        if let position = builder.index.listPosition(of: block), position > 0 {
            try requireModeledBlock(builder.index.list(of: block)[position - 1])
        }
        if !deferredBlockIDs.isEmpty {
            // A join writes the source and the previous sibling's last
            // descendant, the block before it in preorder; its children move
            // into its place.
            let index = builder.index
            let list = index.list(of: block)
            if let position = index.listPosition(of: block), let depth = index.entries[block]?.depth {
                if position > 0 { try requireEditableBlock(list[position - 1]) }
                var next = position + 1
                while next < list.count, let entry = index.entries[list[next]], entry.depth > depth {
                    try requireEditableBlock(entry.id)
                    next += 1
                }
            }
        }
        return try writer.joinBlocks(block: block)
    }

    @discardableResult
    func setBlockType(block: String, to node: String, props: [(key: String, value: YAnyValue)] = []) throws -> Data {
        try requireUnlockedBlock(block)
        return try writer.setBlockType(block: block, to: node, props: props)
    }

    // MARK: - Selection and composition

    /// Captures both endpoints atomically. Unsupported/opaque blocks and
    /// out-of-bounds offsets throw without replacing the previous selection.
    func setSelection(_ selection: EditorSelection?) throws {
        try requireAttached()
        if let selection {
            try requireEditableBlock(selection.anchor.blockID)
            try requireEditableBlock(selection.head.blockID)
        }
        self.selection = try selection.map { try RelativeEditorSelection($0, index: builder.index) }
    }

    /// Resolves against the current replica, not the possibly deferred surface.
    /// A removed/replaced/non-addressable text invalidates the selection.
    func currentSelection() throws -> EditorSelection? {
        try requireAttached()
        return selection?.resolve(in: doc, index: builder.index)
    }

    /// `currentSelection` endpoint by endpoint, so a surface can fall back from
    /// one whose block disappeared to the one that survived. Nil when there is
    /// no selection.
    func currentSelectionEndpoints() throws -> (anchor: EditorPosition?, head: EditorPosition?)? {
        try requireAttached()
        return selection.map {
            ($0.anchor.resolve(in: doc, index: builder.index), $0.head.resolve(in: doc, index: builder.index))
        }
    }

    // MARK: - Navigation (PR10b)

    /// Every block in document order with the handle this engine's index
    /// gives it. Reads only.
    func navigationEntries() -> [NativeNavigationEntry] {
        guard !isDetached else { return [] }
        let generation = builder.index.generation
        var entries: [NativeNavigationEntry] = []
        func entry(_ snapshot: NativeBlockSnapshot) -> NativeNavigationEntry {
            var entry = NativeNavigationEntry(BlockSnapshot(snapshot), handle: snapshot.handle)
            if snapshot.block.node == "table", let container = builder.index.entries[snapshot.id]?.container {
                entry.text = NativeBlockPreview.tableText(in: container)
            }
            return entry
        }
        for snapshot in NativeBlockProjection.project(doc, generation: generation).blocks {
            entries.append(entry(snapshot))
            // A familiar group's blocks follow its card (PR12c): find and the
            // outline reach into its columns, column after column.
            guard snapshot.block.node == "columnList", let list = builder.index.entries[snapshot.id]?.container,
                ColumnGroup.read(list, id: snapshot.id).isFamiliar
            else { continue }
            for column in ColumnGroup.columnTypes(of: list) {
                for block in NativeBlockProjection.columnBlocks(column, generation: generation) {
                    var child = entry(block)
                    child.group = snapshot.handle
                    entries.append(child)
                }
            }
        }
        return entries
    }

    /// The column of group `group` holding the block `handle` names, while
    /// the group and the block are still those (PR12c). O(group).
    func locateColumn(_ handle: NativeBlockHandle, group: NativeBlockHandle) -> String? {
        guard locate(group) != nil, handle.generation == builder.index.generation,
            let list = builder.index.entries[group.stringID]?.container
        else { return nil }
        let read = ColumnGroup.read(list, id: group.stringID)
        guard read.isFamiliar else { return nil }
        for (column, type) in zip(read.columns, ColumnGroup.columnTypes(of: list))
        where NativeBlockProjection.columnBlocks(type, generation: handle.generation).contains(where: {
            $0.handle == handle
        }) {
            return column.id
        }
        return nil
    }

    /// The block `handle` names, while it is still that block: same index
    /// generation, same container item, not deleted.
    func locate(_ handle: NativeBlockHandle) -> String? {
        guard !isDetached, let entry = builder.index.entries[handle.stringID], entry.handle == handle,
            !entry.containerItem.deleted
        else { return nil }
        return handle.stringID
    }

    // MARK: - Awareness (PR10)

    /// The selection as y-prosemirror's cursor field: the relative positions
    /// captured when it was set, direction kept. Never writes the replica.
    func awarenessCursor() -> AwarenessCursor? {
        guard !isDetached, let selection else { return nil }
        return AwarenessCursor(anchor: selection.anchor.relative.json, head: selection.head.relative.json)
    }

    /// `position` as a relative position a peer could publish (tests and the
    /// UI test host's fake peer).
    func awarenessPosition(_ position: EditorPosition) -> YRelativePositionJSON? {
        guard !isDetached else { return nil }
        return (try? RelativeEditorPosition(position, index: builder.index))?.relative.json
    }

    /// Where a peer's published position lands, or nil when it cannot be shown.
    /// The position is untrusted wire data: a root name that does not exist is
    /// never resolved (yjs's `doc.get` would create it), a malformed position
    /// is nil (never `replicaFailSafe`), and nothing here writes the replica.
    /// Text inside a block's own `XmlText` is a caret place; anything else in
    /// a block (inline nodes, a table cell, a column, a preview) is the block.
    func peerPlace(_ json: YRelativePositionJSON) -> PeerCursorPlace? {
        guard !isDetached else { return nil }
        let relative = YRelativePosition(json: json)
        if relative.item == nil, let tname = relative.tname, doc.share[tname] == nil { return nil }
        guard let absolute = try? relative.resolve(in: doc), absolute.type.item?.deleted != true,
            let index = Int(exactly: absolute.index), let blockID = builder.index.blockID(for: absolute.type),
            let entry = builder.index.entries[blockID]
        else { return nil }
        let length = entry.textType.flatMap { Int(exactly: $0.length) } ?? 0
        if entry.isProjectable, let text = entry.textType, absolute.type === text {
            return .text(EditorPosition(blockID: blockID, offset: min(index, length), assoc: absolute.assoc))
        }
        if entry.isProjectable, entry.isSimpleContainer, let element = entry.element,
            builder.index.isSourceText(blockID) || isCellText(entry)
                || (element.typeRef.flatMap({
                    if case .xmlElement(let name) = $0 { return NativeBlockPreview.proseNodes.contains(name) }
                    return false
                }) == true),
            entry.textType != nil || entry.hasInlineObjects || isCellText(entry) || element.length == 0
        {
            if absolute.type === element {
                let parts = RelativeEditorPosition.parts(of: element)
                let offset = parts.prefix(min(index, parts.count)).reduce(0) { $0 + $1.width }
                return .text(EditorPosition(blockID: blockID, offset: offset, assoc: absolute.assoc))
            }
            if entry.hasInlineObjects || isCellText(entry), absolute.type.typeRef == .xmlText,
                absolute.type.item?.parentType === element,
                let part = RelativeEditorPosition.parts(of: element).first(where: { $0.type === absolute.type })
            {
                return .text(
                    EditorPosition(
                        blockID: blockID, offset: part.start + min(index, part.width), assoc: absolute.assoc))
            }
        }
        return .block(blockID)
    }

    /// Captures an insertion anchor, normally the current selection's head.
    /// An explicit offset lets a surface begin composition before reporting its
    /// selection. The composed string is an insertion, not a replacement range.
    /// `assoc` defaults to left affinity so a peer append stays after an IME
    /// begun at end-of-text. With no explicit offset the head's affinity wins.
    /// Explicit offsets into deferred blocks throw `.composingBlock`; a restart
    /// from the existing relative selection is allowed without `at:`.
    func compositionBegan(blockID: String, at offset: Int? = nil, assoc: Int = -1) throws {
        try requireCompositionBoundary()
        if offset != nil { try requireEditableBlock(blockID) }
        guard composition == nil else { throw DocumentEngineError.compositionAlreadyActive }
        let position: EditorPosition
        if let offset {
            position = EditorPosition(blockID: blockID, offset: offset, assoc: assoc)
        } else {
            guard let head = try currentSelection()?.head, head.blockID == blockID else {
                throw DocumentEngineError.invalidPosition
            }
            position = head
        }
        try beginComposition(blockID: blockID, range: position.offset..<position.offset, assoc: position.assoc)
    }

    /// Captures both endpoints of a same-block replacement range before UIKit
    /// owns the marked text. The commit replaces exactly that span, so a
    /// selected-text composition writes once instead of inserting beside it.
    func compositionBegan(blockID: String, replacing range: Range<Int>) throws {
        try requireCompositionBoundary()
        try requireEditableBlock(blockID)
        guard composition == nil else { throw DocumentEngineError.compositionAlreadyActive }
        try beginComposition(blockID: blockID, range: range, assoc: -1)
    }

    private func beginComposition(blockID: String, range: Range<Int>, assoc: Int) throws {
        let captured = try RelativeEditorRange(blockID: blockID, range: range, assoc: assoc, index: builder.index)
        // Selection can address any projectable single text; composing also
        // requires a block or scoped source the writer supports.
        guard let entry = builder.index.entries[blockID], let element = entry.element,
            case .xmlElement(let node)? = element.typeRef,
            writer.schemas[node] != nil || isCellText(entry) || isSourceText(entry)
        else { throw DocumentEngineError.invalidPosition }
        composition = CompositionQueue(range: captured)
        compositionGeneration &+= 1
        deferredBlockIDs.insert(blockID)
        // A previous composition may have ended logically inside applyPatch,
        // with its completion event still queued. Keep deferral continuous.
        if !isDeferringComposition {
            isDeferringComposition = true
            surface?.setCompositionDeferred(true)
        }
    }

    /// Writes once at the resolved anchor through the existing local-user
    /// writer. A deleted, replaced, or opaque target drops the write and returns
    /// the empty update. Discarded deltas (including the write's own) are replaced
    /// by one current snapshot; callers can broadcast the returned update.
    @discardableResult
    func compositionCommitted(text: String) throws -> Data {
        switch try commitComposition(text: text, persist: nil) {
        case .committed(let update, _): return update
        case .orphaned: return Data([0, 0])
        }
    }

    /// The durable commit: the same single write as one `NativeEditCommand`
    /// (`commandID`, the current revision, the resolved replica range), but patch
    /// delivery stays held until `persist` has journaled the incremental bytes.
    /// A target that was deleted or replaced is reported as `.orphaned` and
    /// never redirected into a new text under the same block id.
    @discardableResult
    func compositionCommitted(
        text: String, commandID: UUID, persist: (NativeEditCommand, Data) throws -> Void
    ) throws -> CompositionCommitResult {
        try withoutActuallyEscaping(persist) { try commitComposition(text: text, commandID: commandID, persist: $0) }
    }

    private func commitComposition(
        text: String, commandID: UUID = UUID(), persist: ((NativeEditCommand, Data) throws -> Void)?
    ) throws -> CompositionCommitResult {
        try requireCompositionBoundary()
        guard let composing = composition else { throw DocumentEngineError.compositionNotActive }
        guard let range = composing.range.resolve(in: doc, index: builder.index) else {
            finishComposition(origin: .other)
            return .orphaned
        }
        let blockID = composing.blockID
        // One identified command, so the write's own echo is stamped and the
        // durable owner's unjournaled-transaction guard does not fire.
        let command = NativeEditCommand(
            id: commandID, baseRevision: revision, blockID: blockID, range: range, replacement: text)
        nativeCommand = command
        nativeEmission = 0
        selectionBeforeCommand = selection
        defer { selectionBeforeCommand = nil }
        let update: Data
        do {
            update = try writer.transaction { _ in
                // A cell paragraph or source surface uses its own element lookup; a block keeps the writer's own lookup.
                if let entry = builder.index.entries[blockID], isSourceText(entry), let element = entry.element,
                    case .xmlElement(let node)? = element.typeRef
                {
                    try validateSourceReplacement(entry, node: node, range: range, with: text)
                    try writer.replaceSourceText(
                        in: element, range: range, with: text,
                        block: SourceTarget.ownerID(of: blockID) ?? blockID)
                } else if let entry = builder.index.entries[blockID], isCellText(entry) {
                    try writer.replaceText(in: try textTarget(entry), range: range, with: text)
                } else {
                    try writer.replaceText(block: blockID, range: range, with: text)
                }
                // Capture before cleanup/observers can edit or replace the text.
                // Refresh only this entry in a temporary index: an empty element
                // can now have the XmlText the writer just created. A failed
                // capture propagates through the same error/rebuild path as a
                // writer failure; it is never silently converted to nil.
                var captureIndex = builder.index
                captureIndex.refresh(blockID)
                let caret = EditorPosition(
                    blockID: blockID, offset: range.lowerBound + text.utf16.count, assoc: -1)
                selection = try RelativeEditorSelection(
                    EditorSelection(anchor: caret, head: caret), index: captureIndex)
            }
        } catch {
            nativeCommand = nil
            if !isDetached { finishComposition(origin: .other) }
            throw error
        }
        guard !isDetached else {
            nativeCommand = nil
            return .committed(update, foldsOtherChanges: true)
        }
        unconfirmedNativeUpdate = update
        do {
            try persist?(command, update)
        } catch {
            // Transactions have no rollback. Stop all authoring and delivery,
            // drop the provisional display and keep the unconfirmed bytes only
            // for diagnostics; nothing retries against the mutated graph.
            nativeCommand = nil
            nativeWriteFailed = true
            buffered = []
            composition = nil
            if isDeferringComposition {
                isDeferringComposition = false
                deferredBlockIDs = []
                isWholeListDeferred = false
                surface?.setCompositionDeferred(false)
            }
            throw error
        }
        revision += 1
        unconfirmedNativeUpdate = nil
        nativeCommand = nil
        // The snapshot also contains discarded peer changes, so an optimistic
        // surface must apply it even when it already displayed the marked text.
        // It is the commit's echo: stamped with its command.
        let folds = composition?.foldsOtherChanges ?? true
        finishComposition(
            origin: .other,
            echo: NativePatchStamp(commandID: command.id, baseRevision: command.baseRevision, emission: nativeEmission))
        return .committed(update, foldsOtherChanges: folds || isWholeListDeferred)
    }

    /// No write. The caret returns to the resolved start of the replaced span,
    /// so a cancelled composition leaves the selection where it began.
    func compositionCancelled() throws {
        try requireCompositionBoundary()
        guard let composing = composition else { throw DocumentEngineError.compositionNotActive }
        if let range = composing.range.resolve(in: doc, index: builder.index) {
            let caret = EditorPosition(blockID: composing.blockID, offset: range.lowerBound, assoc: -1)
            selection = try RelativeEditorSelection(EditorSelection(anchor: caret, head: caret), index: builder.index)
        }
        finishComposition(origin: .other)
    }

    private func finishComposition(origin: BlockPatchOrigin, echo: NativePatchStamp? = nil) {
        guard let composing = composition else { return }
        let change: BlockChange
        if !composing.requiresReset, builder.index.isCanonical,
            let entry = builder.index.entries[composing.blockID]
        {
            change = .replaceBlock(blockID: entry.id, block: BlockSnapshot(builder.nativeSnapshot(entry)))
        } else {
            change = .reset(
                NativeBlockProjection.project(doc, generation: builder.index.generation).blocks.map(BlockSnapshot.init))
        }
        composition = nil
        buffered.append(.patch(BlockPatch([change], origin: origin, nativeCommand: echo)))
        buffered.append(.compositionEnded(compositionGeneration))
        flush()
    }

    /// Intents after detach are a documented error, not a silent no-op: the
    /// replica is gone, so there is nothing to write and a caller that still
    /// holds the engine has a lifecycle bug.
    private func requireAttached() throws {
        guard !isDetached else { throw DocumentEngineError.detached }
    }

    /// Observer hooks can have no open transaction while cleanup is still
    /// pending. Composition transitions must wait for both phases to finish;
    /// applyPatch runs from afterAllTransactions after the cleanup list is cleared.
    private func requireCompositionBoundary() throws {
        try requireAttached()
        guard !nativeWriteFailed else { throw DocumentEngineError.nativeWriteFailed }
        guard nativeCommand == nil, !holdingDurableRemote,
            doc.transaction == nil, doc.transactionCleanups.isEmpty
        else {
            throw DocumentEngineError.insideTransaction
        }
    }

    private func requireEditableBlock(_ blockID: String) throws {
        try requireAttached()
        guard !nativeWriteFailed else { throw DocumentEngineError.nativeWriteFailed }
        guard nativeCommand == nil, !holdingDurableRemote else { throw DocumentEngineError.insideTransaction }
        guard !isWholeListDeferred, !deferredBlockIDs.contains(blockID) else {
            throw DocumentEngineError.composingBlock
        }
    }

    /// A block a text edit may write: editable, and not opaque. An opaque block
    /// is a locked preserved card (PR02) — the surface never offers one, and no
    /// native edit may change its content or props. A `.lossy` block is a
    /// locked *text* block: it takes text and marks, so this check admits it.
    private func requireTextBlock(_ blockID: String) throws {
        try requireEditableBlock(blockID)
        // Only a block that resolves as opaque is refused: an id the projection
        // cannot place (a non-canonical root) is the writer's to refuse or reset.
        if let block = nativeBlock(blockID), block.block.fidelity.isOpaque {
            throw DocumentEngineError.unsupportedNativeInput
        }
    }

    /// A block a split or type change may write: editable, not opaque, and not
    /// a locked-text `.lossy` block (styled-only `.lossy` blocks are admitted).
    private func requireUnlockedBlock(_ blockID: String) throws {
        try requireEditableBlock(blockID)
        if let block = nativeBlock(blockID),
            block.block.fidelity.isOpaque || block.block.fidelity.isLockedText
        {
            throw DocumentEngineError.unsupportedNativeInput
        }
    }

    /// A block a merge (`joinBlocks`) may write: editable and fully modeled.
    /// Both styled-only and locked-text `.lossy` blocks refuse merges.
    private func requireModeledBlock(_ blockID: String) throws {
        try requireEditableBlock(blockID)
        if let block = nativeBlock(blockID), block.block.fidelity != .modeled {
            throw DocumentEngineError.unsupportedNativeInput
        }
    }

    /// Whether a copied block, or any block nested in it, has a content element
    /// carrying a prop outside its node's schema (the unknown-prop kind of
    /// `.lossy`). Nodes without a prop schema (media, divider) are not judged here.
    private func hasUnknownProp(_ copy: BlockNoteWriter.Copy) -> Bool {
        guard case .element(_, _, let children) = copy else { return false }
        for child in children {
            guard case .element(let node, let props, let nested) = child else { continue }
            if node == "blockGroup" {
                if nested.contains(where: hasUnknownProp) { return true }
            } else if let schema = writer.schemas[node] {
                let known = Set(schema.map(\.key))
                if props.contains(where: { !known.contains($0.key) }) { return true }
            }
        }
        return false
    }

    /// Whether the block is a locked-text `.lossy` block (a prop its schema
    /// does not know, or an unreadable value). Styled-only `.lossy` blocks are
    /// not locked.
    private func isLocked(_ blockID: String) -> Bool {
        guard let block = nativeBlock(blockID) else { return false }
        return block.block.fidelity.isLockedText
    }

    // MARK: - Change signal

    private func record(_ transaction: YTransaction) {
        guard !isDetached else { return }
        stepTransactions?.append(transaction)
        var patch = builder.build(transaction)
        if let command = nativeCommand, patch.origin == .localUser {
            patch.nativeCommand = NativePatchStamp(
                commandID: command.id, baseRevision: command.baseRevision, emission: nativeEmission)
            nativeEmission += 1
        } else if nativeCommand == nil && !holdingDurableRemote && !patch.isEmpty {
            if let onUnjournaledTransaction {
                // No rollback exists for the transaction; freeze like a failed append.
                nativeWriteFailed = true
                buffered = []
                onUnjournaledTransaction()
                return
            }
            revision &+= 1
        }
        patch = filterForComposition(patch)
        guard !patch.isEmpty else { return }
        buffered.append(.patch(patch))
    }

    /// Both recording and reentrant delivery can discover a structural reset.
    /// Latch its input lock before dropping the patch, even if completion later
    /// clears or replaces the queue before the reset reaches the surface.
    private func filterForComposition(_ patch: BlockPatch) -> BlockPatch {
        guard var queue = composition else { return patch }
        let filtered = queue.filter(patch)
        composition = queue
        if queue.requiresReset { isWholeListDeferred = true }
        return filtered
    }

    /// Delivers buffered patches in order. A surface may open a transaction
    /// from `applyPatch` (a UIKit text view does); that transaction's
    /// `afterAllTransactions` re-enters here, sees `isFlushing`, and leaves its
    /// patch in the queue for this outermost loop to drain — never mid-delivery.
    private func flush() {
        guard !isDetached, !isFlushing, nativeCommand == nil, !holdingDurableRemote, !nativeWriteFailed else { return }
        isFlushing = true
        defer { isFlushing = false }
        while !buffered.isEmpty {
            let patches = buffered
            buffered = []
            for event in patches {
                // A surface may detach the engine (or destroy the replica,
                // which detaches it) from `applyPatch`: drop the rest.
                guard !isDetached else { return }
                switch event {
                case .patch(var patch):
                    // A previous delivery can begin composition reentrantly.
                    patch = filterForComposition(patch)
                    if !patch.isEmpty { surface?.applyPatch(patch) }
                case .compositionEnded(let generation):
                    guard generation == compositionGeneration else { continue }
                    isDeferringComposition = false
                    deferredBlockIDs = []
                    isWholeListDeferred = false
                    surface?.setCompositionDeferred(false)
                }
            }
        }
    }

    // MARK: - Teardown

    /// Detaches from the replica. Called by `YDoc.destroy()` through
    /// `onDestroy`, and safe to call directly. Idempotent; after it the engine
    /// holds no hook into the store, delivers nothing, and every intent throws
    /// `DocumentEngineError.detached`.
    /// An engine released without `detach()` (an editor screen closing while
    /// the replica lingers) must not leave its hooks on the replica.
    // detach() reaches the surface through a `@preconcurrency` conformance; the last
    // strong reference must drop on the surface's domain (main today; PR08b's actor
    // must detach explicitly before the engine leaves it).
    deinit {
        detach()
    }

    func detach() {
        guard !isDetached else { return }
        isDetached = true
        buffered = []
        let wasComposing = isDeferringComposition
        isDeferringComposition = false
        deferredBlockIDs = []
        isWholeListDeferred = false
        composition = nil
        selection = nil
        doc.afterTransaction = previousAfterTransaction
        doc.afterAllTransactions = nil
        doc.onDestroy = nil
        if wasComposing { surface?.setCompositionDeferred(false) }
    }
}

/// The outcome of a composition commit. `.orphaned` means the captured target
/// was deleted or replaced: nothing was written, and the caller keeps the text
/// for explicit recovery rather than redirecting it into another block.
enum CompositionCommitResult: Equatable, Sendable {
    /// `foldsOtherChanges`: the final rebuild also carries changes the
    /// composition discarded (or a reset), not only the composed text.
    case committed(Data, foldsOtherChanges: Bool)
    case orphaned
}

/// The engine's lifecycle errors.
enum DocumentEngineError: Error, Equatable {
    case staleNativeCommand, unsupportedNativeInput, nativeWriteFailed
    /// The replica was destroyed (or the engine detached); intents are refused.
    case detached
    case invalidPosition
    case compositionAlreadyActive
    case compositionNotActive
    /// Surface offsets may be stale until final rebuild/completion delivery.
    case composingBlock
    /// Composition transitions require a transaction boundary after all cleanup.
    case insideTransaction
    /// A paste payload past `BlockNoteSubtreePayload`'s bounds (bytes, blocks or
    /// structs). A malformed one is `.unsupportedNativeInput`.
    case payloadTooLarge
}
