import Foundation

/// The native editor's clipboard. Copy gives one line per block; cut is copy
/// plus one range delete; paste replaces the selection with the pasteboard's
/// plain text as one command, newlines splitting blocks. Since PR06d a copy
/// of whole sibling subtrees (`wholeBlocks`, or the block menu's Copy block)
/// also carries their lossless `BlockNoteSubtreePayload`, which a paste at a
/// caret prefers (`NativeInputCoordinator.pasteFromPasteboard`).
public enum NativeClipboard {
    public static func strippingObjectReplacementCharacters(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{fffc}", with: "")
    }

    /// A paste larger than this is refused whole, never written in part. Both
    /// bounds keep one paste under half the 5,000-paragraph document the
    /// performance tests type into: the range command writes every new block in
    /// one transaction and the surface inserts them in one patch.
    public static let maxPasteUTF16 = 200_000
    public static let maxPasteLines = 2_000

    public static func isTooLarge(_ text: String) -> Bool {
        text.utf16.count > maxPasteUTF16
            || text.utf16.lazy.filter { $0 == 0x0A }.count >= maxPasteLines
    }

    /// Every line break (CRLF, CR, U+2028, U+2029, NEL, …) becomes "\n", the
    /// one separator a range command splits blocks at.
    public static func normalizingLineBreaks(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            scalars.append(CharacterSet.newlines.contains(scalar) ? "\n" : scalar)
        }
        return String(scalars)
    }
}
