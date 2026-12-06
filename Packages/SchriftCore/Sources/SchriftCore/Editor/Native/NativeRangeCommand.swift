import Foundation

/// One replacement over a document-ordered range that may span blocks: typing,
/// Backspace/Delete, paste, cut or dictation over a selection, or a pasted
/// newline. The range starts in the command's `blockID` at `startOffset` and
/// ends in `endBlockID` at `endOffset` (replica UTF-16 offsets). `replacement`
/// is plain text in which "\n" splits blocks; `newBlockIDs` names the blocks
/// after the first line, in order. The coordinator mints those ids once, so a
/// block has one model id; the engine refuses a count that does not match the
/// replacement or an id the replica already uses.
public struct NativeRangeCommand: Equatable, Sendable {
    public let startOffset: Int
    public let endBlockID: String
    public let endOffset: Int
    public let replacement: String
    public let newBlockIDs: [String]

    /// The replacement's lines. An empty replacement is one empty line, so a
    /// delete joins the first and last block without creating a block.
    public static func lines(of text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    public init(startOffset: Int, endBlockID: String, endOffset: Int, replacement: String, newBlockIDs: [String]) {
        self.startOffset = startOffset
        self.endBlockID = endBlockID
        self.endOffset = endOffset
        self.replacement = replacement
        self.newBlockIDs = newBlockIDs
    }
}

/// A document-ordered replica UTF-16 selection replaced by a block paste
/// (`.insertSubtrees(payload:replacing:)`). Starts in the command's `blockID`
/// at `startOffset` and ends in `endBlockID` at `endOffset`.
public struct NativePasteRange: Equatable, Sendable {
    public let startOffset: Int
    public let endBlockID: String
    public let endOffset: Int

    public init(startOffset: Int, endBlockID: String, endOffset: Int) {
        self.startOffset = startOffset
        self.endBlockID = endBlockID
        self.endOffset = endOffset
    }
}
