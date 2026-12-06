import Foundation

/// The marks at a selection, read from the surface's runs with ProseMirror's
/// rules, which BlockNote's typing follows.
enum NativeMarkSelection {
    typealias Span = (range: Range<Int>, marks: [TextMark])

    static func spans(_ runs: [InlineRun]) -> [Span] {
        var cursor = 0
        return runs.map { run in
            let length = run.text.utf16.count
            defer { cursor += length }
            return (cursor..<(cursor + length), run.marks.map { TextMark(key: $0.key, valueJSON: $0.valueJSON) })
        }
    }

    /// `$pos.marks()`: inside a run, its marks; at a boundary, the run before's
    /// (else the run after's) without the non-inclusive marks the other side
    /// lacks. An empty block has none.
    static func typing(_ runs: [InlineRun], at offset: Int) -> [TextMark] {
        let spans = spans(runs)
        if let inside = spans.first(where: { $0.range.lowerBound < offset && offset < $0.range.upperBound }) {
            return inside.marks
        }
        let before = spans.last { !$0.range.isEmpty && $0.range.upperBound == offset }
        let after = spans.first { !$0.range.isEmpty && $0.range.lowerBound == offset }
        guard let main = before ?? after else { return [] }
        let other = before == nil ? nil : after
        return main.marks.filter { NativeMark.isInclusive($0.key) || other?.marks.contains($0) == true }
    }

    /// `marksAcross`, for typing over a selection: the first replaced
    /// character's marks, without the non-inclusive marks the character after
    /// the range lacks.
    static func typing(_ runs: [InlineRun], replacing range: Range<Int>) -> [TextMark] {
        let spans = spans(runs)
        guard let first = spans.first(where: { $0.range.contains(range.lowerBound) }) else {
            return typing(runs, at: range.lowerBound)
        }
        let next = spans.first { $0.range.contains(range.upperBound) }
        return first.marks.filter { NativeMark.isInclusive($0.key) || next?.marks.contains($0) == true }
    }

    /// What a Yjs insertion with no explicit marks inherits: the marks of the
    /// character before `offset`.
    static func inherited(_ runs: [InlineRun], at offset: Int) -> [TextMark] {
        guard offset > 0 else { return [] }
        return spans(runs).first { $0.range.contains(offset - 1) }?.marks ?? []
    }

    static func same(_ a: [TextMark], _ b: [TextMark]) -> Bool {
        a.count == b.count && a.allSatisfy(b.contains)
    }

    /// The marks every character of `range` carries, across blocks; nil when
    /// it holds no text. Placeholders and separators carry none and are
    /// skipped, so a half-bold selection reads as not bold.
    static func common(in blocks: [BlockSnapshot], index: ProjectionRangeIndex, range: NSRange) -> [TextMark]? {
        guard range.length > 0, let start = index.textPosition(atUTF16: range.location),
            let end = index.textPosition(atUTF16: NSMaxRange(range), isUpperBound: true)
        else { return nil }
        var common: [TextMark]?
        for position in start.position...end.position
        where !AttributedDocumentProjection.isPlaceholder(blocks[position]) {
            let lower = position == start.position ? start.offset : 0
            let upper = position == end.position ? end.offset : index.entries[position].textRange.length
            let selection = lower..<max(lower, upper)
            for (run, span) in zip(blocks[position].runs, spans(blocks[position].runs))
            where run.inlineObject == nil && span.range.overlaps(selection) {
                common = common.map { $0.filter(span.marks.contains) } ?? span.marks
            }
        }
        return common
    }

    /// The link run around `offset` (the character after it, else before),
    /// extended over neighbours with the same destination.
    static func linkRange(_ runs: [InlineRun], at offset: Int) -> (range: Range<Int>, href: String)? {
        let spans = spans(runs)
        func link(_ span: Span) -> TextMark? { span.marks.first { $0.key == NativeMark.link } }
        guard
            let index = spans.firstIndex(where: { $0.range.contains(offset) && link($0) != nil })
                ?? spans.firstIndex(where: { $0.range.contains(offset - 1) && link($0) != nil }),
            let mark = link(spans[index]), let href = YBlockProjection.linkHref(from: mark.valueJSON)
        else { return nil }
        var lower = index
        var upper = index
        while lower > 0, link(spans[lower - 1]) == mark { lower -= 1 }
        while upper + 1 < spans.count, link(spans[upper + 1]) == mark { upper += 1 }
        return (spans[lower].range.lowerBound..<spans[upper].range.upperBound, href)
    }
}

/// The range a link edit targets, captured when the sheet opens: the
/// selection, or the whole link around a caret. `href` is nil for a new link.
struct NativeLinkTarget: Identifiable, Equatable {
    let id = UUID()
    let range: NSRange
    let label: String
    let href: String?
    /// The document revision `range` was read at.
    let revision: UInt64
    /// The block a new link's caret is in. A caret has no text to recognise it by.
    var caretBlock: String?
}
