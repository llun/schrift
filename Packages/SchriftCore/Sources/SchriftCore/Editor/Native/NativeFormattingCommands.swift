import Foundation

/// One mark change over a document-ordered range that may span blocks: it
/// starts in the command's `blockID` at `startOffset` and ends in
/// `endBlockID` at `endOffset` (replica UTF-16 offsets). `attributes` names
/// only the keys that change (`"null"` removes one), so every other mark in
/// the range, known or not, is kept.
public struct NativeMarkCommand: Equatable, Sendable {
    public let startOffset: Int
    public let endBlockID: String
    public let endOffset: Int
    public let attributes: [TextMark]

    public init(startOffset: Int, endBlockID: String, endOffset: Int, attributes: [TextMark]) {
        self.startOffset = startOffset
        self.endBlockID = endBlockID
        self.endOffset = endOffset
        self.attributes = attributes
    }
}

/// One inline markdown mark shortcut conversion within a single block or table
/// cell: applies `attributes` to `match.bodyRange` and deletes both delimiters
/// in `match.fullRange` in one Yjs transaction.
public struct NativeMarkShortcutCommand: Equatable, Sendable {
    public let match: InlineMarkShortcutMatch
    public let attributes: [TextMark]

    public init(match: InlineMarkShortcutMatch, attributes: [TextMark]) {
        self.match = match
        self.attributes = attributes
    }
}
