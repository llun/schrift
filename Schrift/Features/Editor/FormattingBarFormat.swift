import CoreGraphics
import Foundation

// MARK: - Formatting-bar families

/// What one formatting-bar button stands for when it has a remembered default: a tap
/// applies the default, a long press offers every member, and a pick applies that member
/// and becomes the new default. Defaults are local app preferences (`schrift.` prefix),
/// never a document or server value.
protocol FormattingBarChoice: CaseIterable, Hashable, RawRepresentable, Sendable
where RawValue == String, AllCases == [Self] {
    /// `@AppStorage` key for the remembered default.
    static var preferenceKey: String { get }
    /// What a fresh install, or a stored value this build doesn't know, falls back to.
    static var fallback: Self { get }
    var icon: MaterialIcon { get }
    var labelKey: L10nKey { get }
}

extension FormattingBarChoice {
    /// Resolves the stored preference, tolerating a missing or unknown raw value.
    static func stored(_ rawValue: String) -> Self {
        Self(rawValue: rawValue) ?? fallback
    }
}

/// A family of block kinds one formatting-bar button stands for (list, quote/code).
protocol FormattingBarFormat: FormattingBarChoice {
    /// The member a block already is, if any — keyed on the kind, not its state.
    init?(blockKind: BlockKind)
    /// The kind a block becomes.
    var blockKind: BlockKind { get }
}

// MARK: - List format

/// The three list kinds the formatting bar's single list button stands for.
///
/// The bar used to spend two of its 44pt slots on a bulleted and a checklist button,
/// and offered no numbered list at all. One button now applies the user's
/// **default** list kind on tap; a long press offers all three, and picking one both
/// applies it and makes it the new default. The default is a local app preference
/// (`schrift.` prefix), never a document or server value.
enum ListFormat: String, FormattingBarFormat {
    case bulleted
    case numbered
    case checklist

    static let preferenceKey = "schrift.editor.defaultListFormat"

    /// The bulleted list the bar's first list button always was.
    static let fallback: ListFormat = .bulleted

    /// The format a block already has, if it is a list item. A checklist item matches
    /// whether or not it is checked: the format is the list kind, not its state.
    init?(blockKind: BlockKind) {
        switch blockKind {
        case .bulletItem: self = .bulleted
        case .numberedItem: self = .numbered
        case .checklistItem: self = .checklist
        default: return nil
        }
    }

    /// The kind a block becomes. A new checklist item always starts unchecked.
    var blockKind: BlockKind {
        switch self {
        case .bulleted: .bulletItem
        case .numbered: .numberedItem
        case .checklist: .checklistItem(checked: false)
        }
    }

    var icon: MaterialIcon {
        switch self {
        case .bulleted: .format_list_bulleted
        case .numbered: .format_list_numbered
        case .checklist: .checklist
        }
    }

    var labelKey: L10nKey {
        switch self {
        case .bulleted: .editor_format_bulleted_list
        case .numbered: .editor_slash_numbered_list
        case .checklist: .editor_format_checklist
        }
    }
}

/// The kind a block becomes when the user *taps* a family button with `format` as the
/// default: a block already of that format goes back to a paragraph, anything else
/// becomes that format. Keyed on the format, not the exact `BlockKind` — `convertBlock`'s
/// own toggle compares exactly, so a *checked* item tapped with Checklist as the default
/// would merely be unchecked and stay a list, and a `swift` code block tapped with Code
/// as the default would become an unlabelled code block.
func blockKindAfterTapping<Format: FormattingBarFormat>(_ format: Format, current: BlockKind) -> BlockKind {
    Format(blockKind: current) == format ? .paragraph : format.blockKind
}

/// The kind a block should become when the user *picks* `format` from the long-press
/// choices, or nil when it already is that format.
///
/// Distinct from a tap on a family button (`blockKindAfterTapping`), which turns a block
/// already of that format back into a paragraph. A pick is a choice, not a toggle:
/// choosing "Checklist" for a checklist item must not strip the list or reset a checked
/// item to unchecked, and choosing "Code" for a `swift` block must keep its language.
func blockKindAfterChoosing<Format: FormattingBarFormat>(_ format: Format, current: BlockKind) -> BlockKind? {
    Format(blockKind: current) == format ? nil : format.blockKind
}

// MARK: - Quote format

/// The quote/code pair that shares the formatting bar's second family button, on the same
/// tap/long-press terms as `ListFormat`. A code block matches whatever its language, so
/// picking Code for a fenced `swift` block keeps the language, and a tap removes it.
enum QuoteFormat: String, FormattingBarFormat {
    case quote
    case code

    static let preferenceKey = "schrift.editor.defaultQuoteFormat"

    /// Quote: the first of the two buttons this one replaced.
    static let fallback: QuoteFormat = .quote

    init?(blockKind: BlockKind) {
        switch blockKind {
        case .quote: self = .quote
        case .codeBlock: self = .code
        default: return nil
        }
    }

    var blockKind: BlockKind {
        switch self {
        case .quote: .quote
        case .code: .codeBlock(language: "")
        }
    }

    var icon: MaterialIcon {
        switch self {
        case .quote: .format_quote
        case .code: .data_object
        }
    }

    var labelKey: L10nKey {
        switch self {
        case .quote: .editor_format_quote
        case .code: .editor_format_code_block
        }
    }
}

// MARK: - Text style

/// The inline styles that share the formatting bar's text-style button, on the same
/// tap/long-press terms as the block families. Not a `FormattingBarFormat`: bold, italic
/// and link change the selection, not the block's kind.
enum TextStyleFormat: String, FormattingBarChoice {
    case bold
    case italic
    case link

    static let preferenceKey = "schrift.editor.defaultTextStyle"

    /// Bold: the first of the three buttons this one replaced.
    static let fallback: TextStyleFormat = .bold

    /// The marker `applyInlineMarker` wraps the selection in; nil for a link, which
    /// opens the link editor instead.
    ///
    /// Italic is `_`, and `*` would be wrong. `InlineMarkdown` honors CommonMark's
    /// flanking rule for underscores, so `_x_` is emphasis that survives a save while
    /// `snake_case` stays literal — and it is what BlockNote itself writes. Wrapping a
    /// selected **bold** word in `*` would produce `***word***`, which this scanner
    /// reads as bold(`*word`) + literal.
    var inlineMarker: String? {
        switch self {
        case .bold: "**"
        case .italic: "_"
        case .link: nil
        }
    }

    var icon: MaterialIcon {
        switch self {
        case .bold: .format_bold
        case .italic: .format_italic
        case .link: .link
        }
    }

    var labelKey: L10nKey {
        switch self {
        case .bold: .editor_format_bold
        case .italic: .editor_format_italic
        case .link: .editor_format_link
        }
    }
}

// MARK: - Scroll-edge fade

/// Which edges of the scrolling bar row have content hidden past them.
struct ScrollFadeEdges: Equatable {
    var leading = false
    var trailing = false
}

/// The edges to fade given the row's scroll geometry, so the bar shows that it scrolls.
/// Offset 0 is the leading edge in either layout direction. `tolerance` absorbs the
/// sub-point rounding that would otherwise leave a fade on a row that exactly fits.
func scrollFadeEdges(
    contentOffsetX: CGFloat, contentWidth: CGFloat, containerWidth: CGFloat, tolerance: CGFloat = 1
) -> ScrollFadeEdges {
    guard contentWidth > containerWidth + tolerance else { return ScrollFadeEdges() }
    return ScrollFadeEdges(
        leading: contentOffsetX > tolerance,
        trailing: contentOffsetX + containerWidth < contentWidth - tolerance)
}

// MARK: - Inline marker wrapping

/// Wraps or unwraps an inline markdown marker (e.g. `**`, `_`, `` ` ``)
/// around the given UTF-16 range. A collapsed selection inserts a marker pair
/// and places the caret between them; a selection already wrapped by the
/// marker is unwrapped (toggle).
func wrapInlineMarker(text: String, range: NSRange, marker: String) -> (text: String, selection: NSRange) {
    let source = text as NSString
    let markerLength = (marker as NSString).length
    var range = range
    range.location = min(max(0, range.location), source.length)
    range.length = min(max(0, range.length), source.length - range.location)

    if range.length > 0 {
        let before = NSRange(location: range.location - markerLength, length: markerLength)
        let after = NSRange(location: range.location + range.length, length: markerLength)
        if before.location >= 0,
            after.location + after.length <= source.length,
            source.substring(with: before) == marker,
            source.substring(with: after) == marker,
            hugsDelimiterRuns(ofExactly: marker, around: range, in: source)
        {
            var unwrapped = source.replacingCharacters(in: after, with: "")
            unwrapped = (unwrapped as NSString).replacingCharacters(in: before, with: "")
            return (unwrapped, NSRange(location: range.location - markerLength, length: range.length))
        }
        let selected = source.substring(with: range)
        let wrapped = source.replacingCharacters(in: range, with: marker + selected + marker)
        return (wrapped, NSRange(location: range.location + markerLength, length: range.length))
    }

    let inserted = source.replacingCharacters(in: range, with: marker + marker)
    return (inserted, NSRange(location: range.location + markerLength, length: 0))
}

/// Whether the delimiter runs hugging `range` are **exactly** `marker`'s length.
///
/// Without this the unwrap branch lets a short marker eat a longer run. Applying
/// `*` to the selected word of `**word**` finds a `*` on each side, unwraps, and
/// silently downgrades bold to italic — invisibly, because the block editor draws
/// markdown syntax at zero width. The same destruction is reachable from the
/// shipping toolbar: Italic (`_`) on a hand-typed `__word__` used to yield
/// `_word_`. Now both wrap instead, and nothing is lost.
func hugsDelimiterRuns(ofExactly marker: String, around range: NSRange, in source: NSString) -> Bool {
    let markerString = marker as NSString
    guard markerString.length > 0 else { return true }
    let unit = markerString.character(at: 0)
    // Every marker the editor uses is one character repeated. A mixed marker has
    // no single run to measure, so the substring match alone decides.
    guard (0..<markerString.length).allSatisfy({ markerString.character(at: $0) == unit }) else { return true }

    var leading = 0
    var index = range.location - 1
    while index >= 0, source.character(at: index) == unit {
        leading += 1
        index -= 1
    }

    var trailing = 0
    index = range.location + range.length
    while index < source.length, source.character(at: index) == unit {
        trailing += 1
        index += 1
    }

    return leading == markerString.length && trailing == markerString.length
}
