import Foundation

struct BlockShortcutMatch: Equatable {
    let kind: BlockKind
    let remainderText: String
    /// The number a typed "3. " starts its list at; nil for 1 (or 0), where a list starts anyway, and
    /// past 999,999, the largest `start` the document engine takes (the item still converts).
    var listStart: Int? = nil
}

/// Notion-style typing shortcuts: when a paragraph's text starts with a
/// markdown prefix followed by a space, the block converts and the prefix is
/// consumed. Checked on every text change of a paragraph block.
func detectMarkdownShortcut(text: String) -> BlockShortcutMatch? {
    if let heading = detectHeadingShortcut(text: text) {
        return heading
    }
    for (prefix, checked) in [("[] ", false), ("[ ] ", false), ("[x] ", true), ("[X] ", true)] {
        if text.hasPrefix(prefix) {
            return BlockShortcutMatch(
                kind: .checklistItem(checked: checked), remainderText: String(text.dropFirst(prefix.count)))
        }
    }
    for prefix in ["- ", "* ", "+ "] {
        if text.hasPrefix(prefix) {
            return BlockShortcutMatch(kind: .bulletItem, remainderText: String(text.dropFirst(prefix.count)))
        }
    }
    if text.hasPrefix("> ") {
        return BlockShortcutMatch(kind: .quote, remainderText: String(text.dropFirst(2)))
    }
    if let numbered = detectNumberedShortcut(text: text) {
        return numbered
    }
    return nil
}

/// Enter-key shortcuts: a paragraph whose entire text is a fence opening or a
/// divider converts on Return instead of splitting.
func detectEnterShortcut(text: String) -> BlockShortcutMatch? {
    if text.hasPrefix("```"), !text.dropFirst(3).contains("`") {
        let language = text.dropFirst(3).trimmingCharacters(in: .whitespaces)
        return BlockShortcutMatch(kind: .codeBlock(language: language), remainderText: "")
    }
    if text == "---" || text == "***" || text == "___" {
        return BlockShortcutMatch(kind: .divider, remainderText: "")
    }
    return nil
}

private func detectHeadingShortcut(text: String) -> BlockShortcutMatch? {
    var level = 0
    var index = text.startIndex
    while index < text.endIndex, text[index] == "#", level < 6 {
        level += 1
        index = text.index(after: index)
    }
    guard level > 0, index < text.endIndex, text[index] == " " else { return nil }
    return BlockShortcutMatch(kind: .heading(level: level), remainderText: String(text[text.index(after: index)...]))
}

private func detectNumberedShortcut(text: String) -> BlockShortcutMatch? {
    var index = text.startIndex
    var digits = 0
    while index < text.endIndex, text[index].isNumber, digits < 10 {
        digits += 1
        index = text.index(after: index)
    }
    guard digits >= 1, digits <= 9, index < text.endIndex else { return nil }
    let digitsEnd = index
    guard text[index] == "." || text[index] == ")" else { return nil }
    index = text.index(after: index)
    guard index < text.endIndex, text[index] == " " else { return nil }
    // Non-ASCII numerals parse to nil and still convert, as before.
    let number = Int(String(text[text.startIndex..<digitsEnd]))
    return BlockShortcutMatch(
        kind: .numberedItem, remainderText: String(text[text.index(after: index)...]),
        listStart: number.flatMap { (2...999_999).contains($0) ? $0 : nil })
}
