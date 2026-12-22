import Foundation

/// The accent a document's tile is tinted with, chosen from the avatar palette by hashing the
/// document id. Stable across launches, devices and renames (the id never changes), so a
/// document keeps its colour; the lower-cased canonical string keeps it independent of how
/// the UUID happens to be formatted.
func docTileTint(for id: UUID) -> (light: UInt32, dark: UInt32) {
    avatarColorPalette[docTileTintIndex(for: id)]
}

func docTileTintIndex(for id: UUID) -> Int {
    avatarColorIndex(for: id.uuidString.lowercased())
}

/// How strongly the accent is laid over the page to make the tile's soft fill.
let docTileTintOpacity: Double = 0.16

/// A document's one-line excerpt for a row: runs of whitespace (including the newlines of a
/// multi-paragraph excerpt) collapse to single spaces, and a blank excerpt is `nil`.
func docRowExcerptText(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return collapsed.isEmpty ? nil : collapsed
}

/// An excerpt as a VoiceOver label speaks it: at most `limit` characters, cut back to the last
/// word boundary and ended with an ellipsis. A run with no boundary inside the limit is cut at
/// the limit. An excerpt that already fits is returned unchanged.
func docRowSpokenExcerpt(_ excerpt: String, limit: Int = 100) -> String {
    guard excerpt.count > limit else { return excerpt }
    let head = excerpt.prefix(limit)
    let boundary = head.lastIndex(where: { $0.isWhitespace }) ?? head.endIndex
    let kept = head[..<boundary].trimmingCharacters(in: .whitespacesAndNewlines)
    return (kept.isEmpty ? head.trimmingCharacters(in: .whitespacesAndNewlines) : kept) + "…"
}

/// How many lines a row's title may use. Stacked (accessibility) rows keep their three; a row
/// with a second line of detail lets the title wrap to two so similar names stay
/// distinguishable. The sidebar has room for the second line whether or not the row has one of
/// its own, and a title cut to one there is truncation, not restraint.
func docRowTitleLineLimit(hasDetailLine: Bool, isStacked: Bool, inSidebar: Bool = false) -> Int {
    if isStacked { return 3 }
    return hasDetailLine || inSidebar ? 2 : 1
}
