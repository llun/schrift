import Foundation
import Observation
import UIKit

/// One block as navigation sees it (PR10b): its generation-safe handle (nil
/// for the one-shot reader, whose surface never changes), id, heading level
/// and plain text.
struct NativeNavigationEntry: Equatable, Sendable {
    var handle: NativeBlockHandle?
    var blockID: String
    var level: Int?
    var text: String
    /// Inline runs retained only when `hasInlineObjects`, every chip kept a chip: navigation
    /// re-resolves cached interlink titles, and find maps a match back onto the chip's character.
    var runs: [InlineRun]
    /// The column group this block is in (PR12c); nil for a document block.
    var group: NativeBlockHandle?

    init(_ block: BlockSnapshot, handle: NativeBlockHandle?) {
        self.handle = handle
        blockID = block.id
        let own = block.clippedVisibleText()
        // A card's words are its own: a table's cells, a media or file block's name and caption.
        // shortcut: a one-shot reader finds only a table's previewed cells; the engine's own list
        // (`navigationEntries`) reads them all. Carry the full text in the preview if that reader
        // ever shows long tables.
        text = own.isEmpty ? block.preview?.navigationText ?? own : own
        runs =
            block.hasInlineObjects
            // Every chip stays a chip — a page link, a mention, inline math — so find can map its
            // spelling back onto the one character the surface draws for it.
            ? block.runs.map { run in
                guard let inline = run.inlineObject else { return run }
                return InlineRun(inlineObject: inline.clippedForDisplay())
            } : []
        if block.node == "heading", case .int(let level)? = block.props.first(where: { $0.key == "level" })?.value {
            self.level = level
        }
    }

    func resolvedText(titleForDocument: (UUID) -> String?) -> String {
        guard !runs.isEmpty else { return text }
        return runs.map { run in
            if let inline = run.inlineObject {
                return inline.clippedVisibleText(titleForDocument: titleForDocument)
            }
            return run.text
        }.joined()
    }

    /// `range` in this entry's text as find reads it (a chip spelled out: its page title, `@name`,
    /// the math source) as a range in the text the surface displays, where a chip is its one
    /// placeholder character. A match that touches a chip's own words takes in that whole character,
    /// so the tint lands on what is really on screen. Nil when the range is not inside the text.
    func displayedRange(of range: Range<Int>, titleForDocument: (UUID) -> String?) -> Range<Int>? {
        guard !runs.isEmpty else { return range.upperBound <= text.utf16.count ? range : nil }
        var spelled = 0
        var displayed = 0
        var lower: Int?
        var upper: Int?
        for run in runs {
            let shown = run.inlineObject.map { $0.clippedVisibleText(titleForDocument: titleForDocument) } ?? run.text
            let length = shown.utf16.count
            let shownLength = run.text.utf16.count
            let isChip = run.inlineObject != nil
            if lower == nil, range.lowerBound < spelled + length {
                lower = displayed + (isChip ? 0 : range.lowerBound - spelled)
            }
            if upper == nil, range.upperBound <= spelled + length {
                upper = displayed + (isChip ? shownLength : range.upperBound - spelled)
            }
            spelled += length
            displayed += shownLength
        }
        guard let lower, let upper, upper > lower else { return nil }
        return lower..<upper
    }
}

/// Outline, find and "continue reading" for the native editor (PR10b), over
/// the classic pure rules (`DocumentOutline.swift`, `ReadingPositionStore`)
/// and the classic sheet: each native block is offered to them as an
/// `EditorBlock` whose id is stable for this open. A jump goes through the
/// block's `NativeBlockHandle`, checked on the replica session (`.locate`):
/// a block replaced since the outline was read (a move, a rebuilt replica)
/// does not jump. A jump unfolds the toggles above its target (view state)
/// and scrolls; it never writes the replica, and moves the selection only on a
/// deliberate VoiceOver jump.
@MainActor @Observable
final class NativeDocumentNavigation {
    /// The blocks the outline and find read: the document's, each familiar
    /// column group's blocks after its card (PR12c).
    private(set) var blocks: [EditorBlock] = []
    /// The document's own blocks: what the reading position reads (a column
    /// block is never a place to restore).
    @ObservationIgnored private var documentBlocks: [EditorBlock] = []
    /// A find or outline result in a column (PR12c): the presenter opens the
    /// column editor on group `group`, column `column`, at block `block`.
    @ObservationIgnored var onOpenColumn: ((_ group: String, _ column: String, _ block: String) -> Void)?
    /// A column editor opened from a jump is up (or about to be).
    @ObservationIgnored private(set) var isOpeningColumn = false

    /// The column editor closed: the next result in a column may open one.
    func columnEditorClosed() { isOpeningColumn = false }
    @ObservationIgnored private(set) var entries: [UUID: NativeNavigationEntry] = [:]
    /// Block id → its id for this open, so a refresh keeps the sheet's state.
    @ObservationIgnored private var ids: [String: UUID] = [:]
    private(set) var reading: ReadingPositionSession?
    @ObservationIgnored private let replica: DocumentReplicaSession?
    @ObservationIgnored private weak var surface: NativeTextSurface?
    @ObservationIgnored private weak var textView: NativeTextView?
    @ObservationIgnored private let refreshDelay: Duration
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var restorePending = false
    @ObservationIgnored var voiceOverEnabled: () -> Bool = { UIAccessibility.isVoiceOverRunning }
    @ObservationIgnored var postVoiceOverLayoutChange: (Any?) -> Void = {
        UIAccessibility.post(notification: .layoutChanged, argument: $0)
    }
    /// Cached title resolver for linked documents referenced by interlink chips.
    @ObservationIgnored var documentTitle: (@MainActor (UUID) -> String?)?

    init(
        replica: DocumentReplicaSession?, surface: NativeTextSurface, textView: NativeTextView,
        refreshDelay: Duration = .milliseconds(500)
    ) {
        self.replica = replica
        self.surface = surface
        self.textView = textView
        self.refreshDelay = refreshDelay
    }

    // MARK: - Entries

    /// Reads every block's handle and text from the replica (off main), or
    /// the reader's fixed surface.
    func refresh() async {
        let read: [NativeNavigationEntry]
        if let replica {
            read = await withCheckedContinuation { done in
                replica.mailbox.post(.navigation(reply: { done.resume(returning: $0) }))
            }
        } else {
            read = surface?.blocks.map { NativeNavigationEntry($0, handle: nil) } ?? []
        }
        refreshCount += 1
        let (next, built) = build(read)
        entries = next
        documentBlocks = built.filter { next[$0.id]?.group == nil }
        if built != blocks { blocks = built }
    }

    /// Replica reads this open asked for (tests read the sheet-only cadence).
    @ObservationIgnored private(set) var refreshCount = 0
    /// While the outline sheet is up it follows edits; otherwise nothing is
    /// projected for navigation while anyone types.
    @ObservationIgnored var isOutlinePresented = false {
        didSet {
            if !isOutlinePresented {
                refreshTask?.cancel()
                refreshTask = nil
                // Find closed (a dismiss, a navigation): its tint goes with it.
                showFindHighlight(nil)
            }
        }
    }

    private func build(_ read: [NativeNavigationEntry]) -> ([UUID: NativeNavigationEntry], [EditorBlock]) {
        var seen: Set<String> = []
        var next: [UUID: NativeNavigationEntry] = [:]
        var built: [EditorBlock] = []
        for entry in read {
            // A repeated id is shown but not addressable: it gets an id of its own.
            let id = seen.insert(entry.blockID).inserted ? ids[entry.blockID, default: UUID()] : UUID()
            if ids[entry.blockID] == nil { ids[entry.blockID] = id }
            next[id] = entry
            built.append(editorBlock(entry, id: id))
        }
        return (next, built)
    }

    /// A delivered patch: the open outline follows, at most every `refreshDelay`.
    func documentChanged() {
        // The words under a find tint moved, so it no longer marks them: clear it until the
        // reader steps again.
        showFindHighlight(nil)
        guard isOutlinePresented, refreshTask == nil else { return }
        let delay = refreshDelay
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.refreshTask = nil
            await self?.refresh()
        }
    }

    // MARK: - Find highlight

    /// The tint drawn in the text now, in document offsets; nil when none is.
    @ObservationIgnored private(set) var findHighlight: NSRange?
    /// The match the sheet asked for, kept as asked: a jump unfolds the toggles around it and only
    /// then can it be placed (a block inside a fold is not laid out).
    @ObservationIgnored private var requestedHighlight: FindMatch?

    /// Tints `match` — the word find stepped to — in the text. Nil, or a match in a block that
    /// has gone, clears it; one in a block folded away waits for the jump that unfolds it.
    ///
    /// Not a text attribute: a patch, a restyle or a composition would each have to fight it, and
    /// none of it may reach the replica.
    func showFindHighlight(_ match: FindMatch?) {
        requestedHighlight = match
        applyHighlight()
    }

    private func applyHighlight() {
        findHighlight = requestedHighlight.flatMap { match -> NSRange? in
            guard let surface, let entry = entries[match.blockID], !surface.isHidden(blockID: entry.blockID),
                // A card is one attachment character: a match in its text scrolls to the card and
                // marks nothing, as a match inside a column does.
                !isCard(entry.blockID),
                let textRange = entry.displayedRange(
                    of: match.range, titleForDocument: documentTitle ?? { _ in nil })
            else { return nil }
            return surface.rangeIndex.documentRange(blockID: entry.blockID, textRange: textRange)
        }
        textView?.findHighlight = findHighlight
    }

    /// `blockID` is drawn as one attachment character (a table, media, math or an unknown node),
    /// so it has no characters a tint could mark.
    private func isCard(_ blockID: String) -> Bool {
        guard let surface, let position = surface.rangeIndex.position(for: blockID),
            surface.blocks.indices.contains(position)
        else { return false }
        return AttributedDocumentProjection.isPlaceholder(surface.blocks[position])
    }

    /// The classic rules read markdown: a heading's literal text is escaped so
    /// `**` or `#` stay text; anything else is taken verbatim (`.unknown`).
    private func editorBlock(_ entry: NativeNavigationEntry, id: UUID) -> EditorBlock {
        let displayText = entry.resolvedText(titleForDocument: documentTitle ?? { _ in nil })
        guard let level = entry.level else { return EditorBlock(id: id, kind: .unknown, text: displayText) }
        let escaped = displayText.map { "\\`*_{}[]()#+-.!~>|".contains($0) ? "\\\($0)" : String($0) }.joined()
        return EditorBlock(id: id, kind: .heading(level: level), text: escaped)
    }

    // MARK: - Jumps

    /// Scrolls to `target` (the outline's title, a heading or a find match).
    /// False when the target is gone or was replaced since it was read.
    /// A match in a column opens the column editor only when `deliberate`
    /// (a tap, Next or Previous), once until it closes; following a query
    /// as it is typed only scrolls to the group's card (PR12c review).
    @discardableResult
    func jump(
        to target: EditorScrollTarget, deliberate: Bool = true, movesVoiceOver: Bool = true
    ) async -> Bool {
        let movesVoiceOver = deliberate && movesVoiceOver && voiceOverEnabled()
        guard let textView, let surface else { return false }
        switch target {
        case .header:
            textView.setContentOffset(CGPoint(x: 0, y: -textView.adjustedContentInset.top), animated: false)
            if movesVoiceOver {
                if let first = surface.blocks.first(where: { !surface.isHidden(blockID: $0.id) }) {
                    moveVoiceOverPosition(toBlock: first.id, in: textView, surface: surface)
                } else {
                    postVoiceOverLayoutChange(textView)
                }
            }
            return true
        case .trailer:
            guard let last = surface.blocks.last else { return false }
            let scrolled = textView.scroll(toBlock: last.id, surface: surface)
            if scrolled, movesVoiceOver {
                moveVoiceOverPosition(toBlock: last.id, in: textView, surface: surface)
            }
            return scrolled
        case .block(let id):
            guard let entry = entries[id], let blockID = await locate(entry), self.surface === surface else {
                return false
            }
            if let group = entry.group {
                guard deliberate else { return textView.scroll(toBlock: group.stringID, surface: surface) }
                // `locate` answered the block's column: the column editor opens there,
                // once (a second reply in flight is dropped).
                guard !isOpeningColumn else { return false }
                isOpeningColumn = true
                onOpenColumn?(group.stringID, blockID, entry.blockID)
                return true
            }
            surface.reveal(blockID)
            // The match find asked for may have been inside a fold this jump just opened: it can be
            // placed only now.
            applyHighlight()
            let scrolled = textView.scroll(toBlock: blockID, surface: surface)
            if scrolled, movesVoiceOver {
                moveVoiceOverPosition(toBlock: blockID, in: textView, surface: surface)
            }
            return scrolled
        }
    }

    /// Moves VoiceOver's reading position to `blockID`'s start without making
    /// `textView` first responder (so Reading mode never raises the keyboard)
    /// and without writing to the replica.
    private func moveVoiceOverPosition(toBlock blockID: String, in textView: NativeTextView, surface: NativeTextSurface)
    {
        guard textView.markedTextRange == nil else { return }
        if let input = textView.inputCoordinator {
            input.focus(at: blockID)
        } else if let entry = surface.rangeIndex.entry(for: blockID) {
            textView.selectedRange = NSRange(location: entry.textRange.location, length: 0)
        }
        postVoiceOverLayoutChange(textView)
    }

    private func locate(_ entry: NativeNavigationEntry) async -> String? {
        guard let replica, let handle = entry.handle else { return entry.blockID }
        return await withCheckedContinuation { done in
            replica.mailbox.post(.locate(handle, group: entry.group, reply: { done.resume(returning: $0) }))
        }
    }

    // MARK: - Continue reading

    /// Remembers where this document is read (the view's document id).
    func enableReadingPosition(
        store: ReadingPositionStore = ReadingPositionStore(), serverOrigin: String, documentID: UUID
    ) {
        guard reading == nil else { return }
        reading = ReadingPositionSession(store: store, serverOrigin: serverOrigin, documentID: documentID)
    }

    /// Decides the restore once per open, and scrolls once the view has a size.
    func restore() {
        guard let reading, let textView else { return }
        // A reader who already scrolled, or tapped to type, keeps their place.
        let scrolled = textView.contentOffset.y + textView.adjustedContentInset.top > 8 || textView.isFirstResponder
        if reading.beginRestore(blocks: documentBlocks, userHasScrolled: scrolled) != nil { restorePending = true }
        layoutPassed()
    }

    /// Called after each layout pass of the text view.
    func layoutPassed() {
        guard let textView, let reading else { return }
        if textView.isTracking || textView.isDecelerating || (restorePending && textView.isFirstResponder) {
            reading.dismissBackToTop()
            reading.cancelPendingRestore()
            restorePending = false
        }
        guard restorePending else { return }
        // TextKit lays out any block on demand: once the view has a size, every block counts as
        // laid out, and one in a folded toggle is unfolded by the jump. One that "Hide completed"
        // keeps off the page is not shown, so there is nowhere to return to.
        let hidden = surface?.checklistHiddenBlockIDs ?? []
        let shown = Set(documentBlocks.map(\.id).filter { !hidden.contains(entries[$0]?.blockID ?? "") })
        let target = reading.takeRestoreScroll(
            presentedBlockIDs: shown, laidOutBlockIDs: textView.bounds.height > 0 ? shown : [],
            voiceOverEnabled: voiceOverEnabled())
        restorePending = reading.hasPendingRestoreScroll
        guard let target else { return }
        Task { await jump(to: .block(target)) }
    }

    /// The outline jumped: the reader chose where to be.
    func noteDeliberateJump() { reading?.noteDeliberateJump(blocks: documentBlocks) }

    func backToTop() {
        reading?.dismissBackToTop()
        guard let textView else { return }
        textView.setContentOffset(CGPoint(x: 0, y: -textView.adjustedContentInset.top), animated: false)
    }

    /// Records the block at the top of the screen (leaving, background).
    func persist() {
        guard let reading, let textView, let surface else { return }
        // Built from the surface now (O(blocks), once per leave): the outline's
        // copy is only kept fresh while the sheet is up.
        let current = build(surface.blocks.map { NativeNavigationEntry($0, handle: nil) }).1
        reading.persist(blocks: current, topVisibleBlockID: textView.topVisibleBlockID().flatMap { ids[$0] })
    }

    isolated deinit { refreshTask?.cancel() }
}

extension NativeTextView {
    /// Puts `blockID`'s first line at the top of the view (clamped at the
    /// end), relocating TextKit's viewport instead of laying out the
    /// document above it. Storage and the selection are untouched.
    @discardableResult
    func scroll(toBlock blockID: String, surface: NativeTextSurface) -> Bool {
        guard let entry = surface.rangeIndex.entry(for: blockID), !surface.isHidden(blockID: blockID),
            let layout = textLayoutManager, let content = layout.textContentManager,
            let location = content.location(content.documentRange.location, offsetBy: entry.range.location)
        else { return false }
        // Estimated heights settle as the viewport lays out: place, then re-place.
        for _ in 0..<3 {
            layout.textViewportLayoutController.relocateViewport(to: location)
            layout.textViewportLayoutController.layoutViewport()
            guard let fragment = layout.textLayoutFragment(for: location) else { return false }
            let top = -adjustedContentInset.top
            let bottom = max(top, contentSize.height - bounds.height + adjustedContentInset.bottom)
            let y = min(max(fragment.layoutFragmentFrame.minY + textContainerInset.top - visibleTopInset, top), bottom)
            if abs(contentOffset.y - y) < 0.5 { break }
            setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
            layoutIfNeeded()
        }
        return true
    }

    /// The block whose fragment is at the top edge of the visible text.
    func topVisibleBlockID() -> String? {
        guard let layout = textLayoutManager else { return nil }
        let y = max(0, contentOffset.y + visibleTopInset - textContainerInset.top + 1)
        return (layout.textLayoutFragment(for: CGPoint(x: 0, y: y)) as? NativeBlockFragment)?.blockID
    }

    /// `topVisibleBlockID`, but nil while the page's header is still in view: rows that hide then must
    /// not scroll the title, or the control just tapped, away.
    func readingBlockID() -> String? { showsPageHeader ? nil : topVisibleBlockID() }

    private var showsPageHeader: Bool { contentOffset.y + visibleTopInset - textContainerInset.top < 0 }

    /// What the person is looking at, to hold still while a rotation, a resize, a text size or rows
    /// that appear re-lay the text: the caret while typing, else the words at the top of the screen.
    enum ReadingPlace: Equatable {
        case caret
        /// A block, and how far into it (0...1) the top edge of the screen falls: a long paragraph
        /// must not jump back to its first line.
        case block(String, fraction: CGFloat)
    }

    /// Nil while the page's header is still in view: the top of the page is its own place.
    func readingPlace() -> ReadingPlace? {
        if isFirstResponder { return .caret }
        let y = contentOffset.y + visibleTopInset - textContainerInset.top
        guard !showsPageHeader, bounds.width > 0,
            let fragment = textLayoutManager?.textLayoutFragment(for: CGPoint(x: 0, y: y + 1)) as? NativeBlockFragment,
            let blockID = fragment.blockID
        else { return nil }
        let frame = fragment.layoutFragmentFrame
        guard frame.height > 0 else { return .block(blockID, fraction: 0) }
        return .block(blockID, fraction: min(max((y - frame.minY) / frame.height, 0), 1))
    }

    func restore(_ place: ReadingPlace, surface: NativeTextSurface) {
        layoutIfNeeded()
        switch place {
        case .caret:
            // Heights above the caret are estimates until the viewport reaches it: show, then re-show.
            for _ in 0..<3 {
                guard let end = selectedTextRange?.end else { return }
                let caret = caretRect(for: end).insetBy(dx: 0, dy: -DocsSpacing.spaceBase)
                guard let y = Self.revealOffset(for: caret, in: self), abs(contentOffset.y - y) >= 0.5 else { return }
                setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
                layoutIfNeeded()
            }
        case .block(let blockID, let fraction):
            guard scroll(toBlock: blockID, surface: surface), let layout = textLayoutManager,
                let content = layout.textContentManager, let entry = surface.rangeIndex.entry(for: blockID),
                let location = content.location(content.documentRange.location, offsetBy: entry.range.location),
                let frame = layout.textLayoutFragment(for: location)?.layoutFragmentFrame
            else { return }
            let top = -adjustedContentInset.top
            let bottom = max(top, contentSize.height - bounds.height + adjustedContentInset.bottom)
            let y = frame.minY + fraction * frame.height + textContainerInset.top - visibleTopInset
            setContentOffset(CGPoint(x: contentOffset.x, y: min(max(y, top), bottom)), animated: false)
            layoutIfNeeded()
        }
    }

    /// The bars over the text. `contentInset` is the page header's room, which scrolls away.
    private var visibleTopInset: CGFloat { adjustedContentInset.top - contentInset.top }

    /// The text offsets TextKit holds in its viewport: everything an overlay may place, and all a
    /// layout pass needs to ask about. Nil before the first layout.
    var visibleTextRange: NSRange? {
        guard let layout = textLayoutManager, let content = layout.textContentManager,
            let viewport = layout.textViewportLayoutController.viewportRange
        else { return nil }
        let start = content.offset(from: content.documentRange.location, to: viewport.location)
        let end = content.offset(from: content.documentRange.location, to: viewport.endLocation)
        guard start != NSNotFound, end != NSNotFound, end >= start else { return nil }
        return NSRange(location: start, length: end - start)
    }
}

extension NativeBlockPreview {
    /// What find reads for a card, bounded as the preview itself is (`Limits`): a table's cells,
    /// a media or file block's name and caption, an image's alt (its caption, else its name).
    fileprivate var navigationText: String {
        switch self {
        case .table(let cells, _, _):
            return cells.flatMap { $0 }.joined(separator: "\n")
        case .image(_, let alt, _, _):
            return alt
        case .video(_, let label, let caption, _):
            return caption.isEmpty || caption == label ? label : "\(label)\n\(caption)"
        case .file(_, let name, _, let caption):
            return caption.isEmpty || caption == name ? name : "\(name)\n\(caption)"
        default:
            return ""
        }
    }
}
