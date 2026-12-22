import UIKit

/// The word find stepped to, tinted over the text (B4).
///
/// Painting only, like the collaborator overlay: it never takes touches, focus or the selection,
/// and it draws from `selectionRects`, so neither storage nor Yjs ever sees it — a temporary
/// highlight that a patch, a restyle or a composition cannot fight. `range` is in document
/// offsets; only text the viewport has laid out is asked about, so a match scrolled out of view
/// draws nothing and costs nothing, and the next layout pass places it.
@MainActor
final class NativeFindHighlightView: UIView {
    /// The tints drawn now, one per visible line of the match (tests read them).
    private(set) var tints: [UIView] = []
    /// The wash's colour, set from the theme by the text view.
    var tint: UIColor = .clear

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Re-places the tint for `range` (document offsets); nil, or a range with no rect on screen,
    /// draws nothing.
    func layout(range: NSRange?, in textView: NativeTextView) {
        frame = textView.bounds
        guard let range, range.length > 0,
            // Off screen draws nothing, so TextKit is not asked for rects it has not laid out: the
            // same skip the collaborator overlay makes.
            textView.visibleTextRange.map({ NSIntersectionRange($0, range).length > 0 }) ?? true,
            let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
            let end = textView.position(from: start, offset: range.length),
            let textRange = textView.textRange(from: start, to: end)
        else { return removeTints() }
        let rects = textView.selectionRects(for: textRange).map(\.rect).filter { !$0.isEmpty && !$0.isNull }
        guard !rects.isEmpty else { return removeTints() }
        while tints.count < rects.count {
            let view = UIView()
            view.layer.cornerRadius = DocsRadius.xs
            insertSubview(view, at: 0)
            tints.append(view)
        }
        while tints.count > rects.count { tints.removeLast().removeFromSuperview() }
        for (view, rect) in zip(tints, rects) {
            // Translucent, as a collaborator's selection is: it lies over the word it marks.
            view.backgroundColor = tint.withAlphaComponent(0.25 * tint.cgColor.alpha)
            view.frame = rect.offsetBy(dx: -textView.bounds.minX, dy: -textView.bounds.minY)
        }
    }

    private func removeTints() {
        tints.forEach { $0.removeFromSuperview() }
        tints = []
    }
}
