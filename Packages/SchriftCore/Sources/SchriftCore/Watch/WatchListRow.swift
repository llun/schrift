import Foundation

/// What one watch row shows: the title's leading emoji (nil → the page glyph), the title
/// without it, and how long ago the document was updated (nil when the time is unknown).
public func watchRowText(
    for document: WatchDocument, now: Date, locale: Locale, untitled: String
) -> (emoji: String?, title: String, age: String?) {
    let parts = docTitleParts(document.title)
    let age = document.updatedAt.map {
        RelativeDateFormatterCache.shared.string(for: $0, relativeTo: now, locale: locale)
    }
    return (
        parts.emoji, parts.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? untitled : parts.title, age
    )
}
