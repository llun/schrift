import UIKit

/// The document-offset ranges painted for find, sorted in document order, and which one is current.
struct NativeFindHighlights: Equatable, Sendable {
    var ranges: [NSRange] = []
    var currentIndex: Int? = nil

    static let empty = NativeFindHighlights()

    /// The current match's document range, when it is visible on this surface.
    var currentRange: NSRange? {
        currentIndex.flatMap { ranges.indices.contains($0) ? ranges[$0] : nil }
    }
}

/// Every find match in view, tinted over the text with the current match stronger and outlined.
///
/// Painting only, like the collaborator overlay: it never takes touches, focus or the selection,
/// and it draws from `selectionRects`, so neither storage nor Yjs ever sees it — a temporary
/// highlight that a patch, a restyle or a composition cannot fight. `ranges` are sorted document
/// offsets; each layout pass binary-searches `onScreenTextRange` so off-screen matches lay out
/// nothing and create no views, and the next scroll pass places them.
@MainActor
final class NativeFindHighlightView: UIView {
    private static let otherAlpha: CGFloat = 0.25
    private static let currentAlpha: CGFloat = 0.38
    private static let currentBorderWidth: CGFloat = 1.5

    private var otherTints: [UIView] = []
    /// The tints drawn now for the current visible match (tests read them).
    private(set) var currentTints: [UIView] = []
    /// All tints drawn now, one per visible line of every visible match (tests read them).
    var tints: [UIView] { otherTints + currentTints }
    /// The wash and outline colour, set from the theme by the text view.
    var tint: UIColor = .clear

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Re-places tints for every match in `highlights` that intersects `textView.onScreenTextRange`.
    func layout(highlights: NativeFindHighlights, in textView: NativeTextView) {
        frame = textView.bounds
        // Off-screen draws nothing, so TextKit is never asked for rects it has not laid out.
        guard !highlights.ranges.isEmpty, let visible = textView.onScreenTextRange, visible.length > 0 else {
            return removeTints()
        }
        let visibleEnd = NSMaxRange(visible)
        var index = firstVisibleIndex(in: highlights.ranges, visibleStart: visible.location)
        var otherRects: [CGRect] = []
        var currentRects: [CGRect] = []
        while index < highlights.ranges.count {
            let range = highlights.ranges[index]
            if range.location >= visibleEnd { break }
            let clipped = NSIntersectionRange(visible, range)
            if clipped.length > 0,
                let start = textView.position(from: textView.beginningOfDocument, offset: clipped.location),
                let end = textView.position(from: start, offset: clipped.length),
                let textRange = textView.textRange(from: start, to: end)
            {
                let rects = textView.selectionRects(for: textRange).map(\.rect).filter { !$0.isEmpty && !$0.isNull }
                if index == highlights.currentIndex {
                    currentRects.append(contentsOf: rects)
                } else {
                    otherRects.append(contentsOf: rects)
                }
            }
            index += 1
        }
        if otherRects.isEmpty && currentRects.isEmpty { return removeTints() }
        place(otherRects, into: &otherTints, isCurrent: false, in: textView)
        place(currentRects, into: &currentTints, isCurrent: true, in: textView)
    }

    /// Binary search for the first sorted range whose end extends past `visibleStart`.
    private func firstVisibleIndex(in ranges: [NSRange], visibleStart: Int) -> Int {
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = low + (high - low) / 2
            if NSMaxRange(ranges[mid]) <= visibleStart {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func place(
        _ rects: [CGRect], into pool: inout [UIView], isCurrent: Bool, in textView: NativeTextView
    ) {
        while pool.count < rects.count {
            let view = UIView()
            view.layer.cornerRadius = DocsRadius.xs
            if isCurrent {
                addSubview(view)
            } else {
                insertSubview(view, at: 0)
            }
            pool.append(view)
        }
        while pool.count > rects.count { pool.removeLast().removeFromSuperview() }
        let alpha = (isCurrent ? Self.currentAlpha : Self.otherAlpha) * tint.cgColor.alpha
        let fill = tint.withAlphaComponent(alpha)
        let borderWidth: CGFloat = isCurrent ? Self.currentBorderWidth : 0
        let borderColor: CGColor? = isCurrent ? tint.cgColor : nil
        for (view, rect) in zip(pool, rects) {
            // Translucent, as a collaborator's selection is: it lies over the word it marks.
            view.backgroundColor = fill
            view.layer.borderWidth = borderWidth
            view.layer.borderColor = borderColor
            view.frame = rect.offsetBy(dx: -textView.bounds.minX, dy: -textView.bounds.minY)
        }
    }

    private func removeTints() {
        otherTints.forEach { $0.removeFromSuperview() }
        otherTints = []
        currentTints.forEach { $0.removeFromSuperview() }
        currentTints = []
    }
}
