import Foundation

/// A document title split into the emoji it leads with (if any) and the text that follows.
public struct DocTitleParts: Equatable {
    public let emoji: String?
    public let title: String

    public init(emoji: String?, title: String) {
        self.emoji = emoji
        self.title = title
    }
}

/// Whether one grapheme cluster is an emoji a user typed to decorate a title.
///
/// `Unicode.Scalar.Properties.isEmoji` alone is too wide: digits, `#` and `*` are emoji
/// scalars (they start keycaps), so "2024 plan" would lose its year. A cluster counts when
/// its first scalar is drawn as an emoji by default, or when it asks for emoji presentation
/// with a variation selector (U+FE0F), which covers "❤️" and the keycap "1️⃣" but not a bare "1".
public func docTitleCharacterIsEmoji(_ character: Character) -> Bool {
    guard let first = character.unicodeScalars.first else { return false }
    if first.properties.isEmojiPresentation { return true }
    return first.properties.isEmoji && character.unicodeScalars.contains { $0.value == 0xFE0F }
}

/// Splits a leading emoji off a title: "🚀 Release checklist" → ("🚀", "Release checklist").
///
/// A title that is *only* an emoji is left whole (there would be nothing left to display), as
/// is one with no leading emoji. Pure, so the Home, Search and watch rows share one rule.
public func docTitleParts(_ rawTitle: String?) -> DocTitleParts {
    let raw = rawTitle ?? ""
    guard let first = raw.first, docTitleCharacterIsEmoji(first) else {
        return DocTitleParts(emoji: nil, title: raw)
    }
    let rest = String(raw.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rest.isEmpty else { return DocTitleParts(emoji: nil, title: raw) }
    return DocTitleParts(emoji: String(first), title: rest)
}

/// A list row's title: split from its leading emoji as `docTitleParts` does, with what is left
/// read as the localized "Untitled document" when it is blank.
///
/// A new page is created with **no** title, and a blank one may be whitespace only, which an
/// `isEmpty` check on the raw string misses — that drew a nameless row. `documentTitle(_:)` is
/// the one rule, so every row agrees.
@MainActor
public func docRowTitleParts(_ rawTitle: String?, loc: LocalizationStore) -> DocTitleParts {
    let parts = docTitleParts(rawTitle)
    return DocTitleParts(emoji: parts.emoji, title: loc.documentTitle(parts.title))
}
