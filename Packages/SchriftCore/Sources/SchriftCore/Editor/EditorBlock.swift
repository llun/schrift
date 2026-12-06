import Foundation

public enum BlockKind: Equatable, Sendable {
    case heading(level: Int)
    case paragraph
    case bulletItem
    case numberedItem
    case checklistItem(checked: Bool)
    case quote
    case codeBlock(language: String)
    case divider
    /// A standalone `![alt](url)` line with an absolute http(s) URL. `alt` and
    /// `url` are raw `String`s, never re-normalized through `URL`: the backend's
    /// `extract_attachments()` matches the embedded url byte-for-byte, so it must
    /// survive the round trip untouched. `text` stays empty.
    case image(alt: String, url: String)
    /// An uploaded file attachment (PDF, docx, …) the document links to.
    ///
    /// Like `.image`, `name` and `url` are raw `String`s and are never
    /// re-normalized through `URL`: the backend's `extract_attachments()`
    /// matches the embedded url byte-for-byte, and the encoder writes exactly
    /// what is held here. `text` stays empty; this is a leaf.
    ///
    /// A block only becomes one when `parseEditorBlocks` is given the server
    /// origin — see `parseAttachmentLink`. Parsed without one, the identical
    /// markdown stays a `.paragraph`, and both forms serialize to the same line.
    case attachment(name: String, url: String)
    /// Markdown the editor doesn't model (tables, nested lists, HTML, relative or
    /// ambiguous images…). The text is preserved verbatim — including newlines —
    /// so a full-overwrite save never destroys content authored elsewhere.
    case unknown
}

public struct EditorBlock: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var kind: BlockKind
    public var text: String
    /// How many levels this block is nested under the list items above it.
    ///
    /// The editor's blocks stay a flat array; nesting is this number, read
    /// against the blocks before it. A block is a child of the nearest earlier
    /// list item one level shallower, which is exactly how markdown indentation
    /// and BlockNote's `blockGroup` children describe the same tree. Only list
    /// items and the media leaves that nest under them (`blockNestsAsLeaf`)
    /// carry a non-zero value, never deeper than `nestingBase` of the block
    /// directly above — `normalizedListIndents` is the rule, and every edit
    /// funnels through it.
    public var indent: Int

    public init(id: UUID = UUID(), kind: BlockKind, text: String = "", indent: Int = 0) {
        self.id = id
        self.kind = kind
        self.text = text
        self.indent = indent
    }
}

/// Content equality ignoring block identities.
func blocksContentEqual(_ lhs: [EditorBlock], _ rhs: [EditorBlock]) -> Bool {
    lhs.count == rhs.count
        && zip(lhs, rhs).allSatisfy { blockContentEqual($0, $1) }
}

/// Whether two blocks show exactly the same thing: same kind, text and nesting level.
func blockContentEqual(_ lhs: EditorBlock, _ rhs: EditorBlock) -> Bool {
    lhs.kind == rhs.kind && lhs.text == rhs.text && lhs.indent == rhs.indent
}

// MARK: - List nesting

/// The deepest a list item may be nested. Deep enough for any real outline,
/// and a bound on what a document from elsewhere can make the editor draw: a
/// markdown line nested deeper than this stays verbatim text.
let maxListIndent = 6

/// Whether a block is a bullet, numbered or checklist item — the kinds that
/// nest, and the kinds that form one list when adjacent.
func blockIsListItem(_ kind: BlockKind) -> Bool {
    switch kind {
    case .bulletItem, .numberedItem, .checklistItem:
        return true
    case .heading, .paragraph, .quote, .codeBlock, .divider, .image, .attachment, .unknown:
        return false
    }
}

/// Whether a block is a leaf that may nest as a child of the list item above
/// it, the way BlockNote nests a photo or a file under a checklist item: an
/// image, an attachment, or a paragraph that is nothing but one link — the
/// spelling an attachment takes when the document is parsed without a server
/// origin (`parseAttachmentLink`), which must nest exactly as the attachment
/// does or an origin-aware parse and an origin-less one would disagree about
/// the document's structure.
///
/// A leaf never has children of its own: `nestingBase` lets the block after a
/// nested leaf go no deeper than the leaf itself.
func blockNestsAsLeaf(_ block: EditorBlock) -> Bool {
    switch block.kind {
    case .image, .attachment:
        return true
    case .paragraph:
        return paragraphIsLinkLine(block.text)
    case .heading, .bulletItem, .numberedItem, .checklistItem, .quote, .codeBlock, .divider, .unknown:
        return false
    }
}

/// A paragraph whose whole text is a single `[label](url)` link on one line —
/// the origin-free shape `parseAttachmentLink` checks first. A newline would
/// put the link's tail at column zero when the serializer indents it.
func paragraphIsLinkLine(_ text: String) -> Bool {
    !text.contains(where: \.isNewline) && attachmentLinkShape(text) != nil
}

/// The deepest the block *after* `previous` may be nested: one level under a
/// list item, the same level as a nested leaf (its sibling — a leaf has no
/// children), and zero after anything else.
func nestingBase(of previous: EditorBlock) -> Int {
    if blockIsListItem(previous.kind) { return previous.indent + 1 }
    if blockNestsAsLeaf(previous), previous.indent > 0 { return previous.indent }
    return 0
}

/// Clamps every block's `indent` to what its position allows: zero for
/// anything that isn't a list item or a nestable leaf (`blockNestsAsLeaf`), and
/// at most `nestingBase` of the block directly above — one level deeper than a
/// list item, level with a nested leaf, zero after anything else.
///
/// Edits are written freely (a conversion, a merge, a move, a deletion) and
/// this restores the invariant afterwards, so no single edit has to reason
/// about the items around it. An item whose parent disappears is adopted by
/// the item that now precedes it, never stranded at a depth nothing reaches.
/// A document with no nested leaves normalizes exactly as before they existed:
/// a leaf at indent zero gives the block after it a base of zero.
func normalizedListIndents(_ blocks: [EditorBlock]) -> [EditorBlock] {
    var result = blocks
    for index in result.indices {
        let allowed: Int
        if index > 0, blockIsListItem(result[index].kind) || blockNestsAsLeaf(result[index]) {
            allowed = min(nestingBase(of: result[index - 1]), maxListIndent)
        } else {
            allowed = 0
        }
        result[index].indent = max(0, min(result[index].indent, allowed))
    }
    return result
}

/// Whether a block's text is read as inline markdown — styled while editing,
/// with its syntax hidden — or kept verbatim.
///
/// This must agree with `InlineMarkdown`, which declines to parse a code
/// block's or an `.unknown` block's text: styling those would show formatting
/// the full-overwrite save would never write. `.divider`, `.image` and
/// `.attachment` are leaves with no text at all.
func rendersInlineMarkdown(_ kind: BlockKind) -> Bool {
    switch kind {
    case .codeBlock, .unknown, .divider, .image, .attachment:
        return false
    case .paragraph, .heading, .bulletItem, .numberedItem, .checklistItem, .quote:
        return true
    }
}

/// 1-based position of the block within its contiguous run of numbered items
/// at the same nesting level.
///
/// Items nested deeper are skipped (a numbered list keeps counting across a
/// sub-list), as are leaves nested deeper (a photo under item 1 does not
/// restart item 2), and the count stops at anything shallower or at a sibling
/// of another list kind — so each level of an outline numbers from 1.
func numberedIndex(of index: Int, in blocks: [EditorBlock]) -> Int {
    let depth = blocks[index].indent
    var position = 1
    var cursor = index - 1
    while cursor >= 0 {
        let level = blocks[cursor].indent
        if level > depth, blockNestsAsLeaf(blocks[cursor]) {
            cursor -= 1
            continue
        }
        guard blockIsListItem(blocks[cursor].kind) else { break }
        if level > depth {
            cursor -= 1
            continue
        }
        guard level == depth, case .numberedItem = blocks[cursor].kind else { break }
        position += 1
        cursor -= 1
    }
    return position
}

/// `numberedIndex(of:in:)` for every block, in one forward pass.
///
/// The reading surface builds every row eagerly (it is deliberately not lazy),
/// so asking `numberedIndex` per row rescanned the list backwards each time —
/// quadratic for a long numbered list. This keeps, per nesting depth, the length
/// of the run of numbered items that a backwards scan from the current position
/// would count, and updates it by the same rules `numberedIndex` applies while
/// walking back: a deeper list item or nested leaf is skipped (the run at a
/// shallower depth survives it), and anything else that is not a same-depth
/// numbered item ends the run at that depth and every deeper one.
public func numberedIndices(in blocks: [EditorBlock]) -> [Int] {
    var runs: [Int] = []
    var result: [Int] = []
    result.reserveCapacity(blocks.count)
    for block in blocks {
        let level = max(block.indent, 0)
        if runs.count <= level { runs.append(contentsOf: repeatElement(0, count: level + 1 - runs.count)) }
        result.append(runs[level] + 1)
        if blockNestsAsLeaf(block) {
            // Skipped only by shallower scans; a same-depth or deeper scan stops here.
            for depth in level..<runs.count { runs[depth] = 0 }
        } else if blockIsListItem(block.kind) {
            for depth in (level + 1)..<max(runs.count, level + 1) { runs[depth] = 0 }
            if case .numberedItem = block.kind { runs[level] += 1 } else { runs[level] = 0 }
        } else {
            for depth in 0..<runs.count { runs[depth] = 0 }
        }
    }
    return result
}
