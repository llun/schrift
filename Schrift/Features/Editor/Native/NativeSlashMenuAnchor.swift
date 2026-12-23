import SwiftUI

/// Where the Mac's slash menu opens: at the caret (B14).
///
/// iPhone and iPad keep it docked above the keyboard, where a thumb reaches it. The Mac has a
/// pointer and a caret in the text, and a menu at the far bottom of the window reads as unrelated
/// to the line being typed — so it opens beside the caret instead, unless there is no caret rect
/// to anchor to (a selection, a surface with no caret placed), in which case it stays docked.
enum NativeSlashMenuAnchor {
    /// The menu's width: fixed, so it reads as a popover on the caret rather than a full-width
    /// sheet at the window's edge.
    static let width: CGFloat = 280
    /// The menu's own row cap (`SlashMenuView`): the height assumed until it is measured.
    static let maxHeight: CGFloat = 4 * DocsSpacing.rowMinHeight
    /// Between the caret and the menu.
    static let gutter = DocsSpacing.space2xs

    /// The menu's top-left corner, in the same space as `caret` and `container` (the text canvas):
    /// just below the caret when it fits there, just above it otherwise, then clamped inside
    /// `container` so a caret on the last line still shows the whole menu.
    static func origin(caret: CGRect, container: CGRect, height: CGFloat = maxHeight) -> CGPoint {
        let below = caret.maxY + gutter
        let above = caret.minY - gutter - height
        let y = min(
            max(below + height <= container.maxY ? below : above, container.minY),
            max(container.minY, container.maxY - height))
        let x = min(max(caret.minX, container.minX), max(container.minX, container.maxX - width))
        return CGPoint(x: x, y: y)
    }
}

/// The slash menu beside the caret, placed by its real height: a short list opened above the line
/// sits on it, and large text does not cover it.
struct SlashMenuAtCaret: View {
    let input: NativeInputCoordinator
    let slash: SlashMenuState
    /// The caret in this view's own space.
    let caret: (GeometryProxy) -> CGRect
    @State private var height = NativeSlashMenuAnchor.maxHeight

    var body: some View {
        GeometryReader { proxy in
            let origin = NativeSlashMenuAnchor.origin(
                caret: caret(proxy), container: CGRect(origin: .zero, size: proxy.size), height: height)
            SlashMenuView(
                query: slash.query, available: input.slashItems, highlightedIndex: slash.highlightedIndex
            ) { item in
                input.applySlashItem(item)
            }
            .frame(width: NativeSlashMenuAnchor.width)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                height = $0
            }
            .offset(x: origin.x, y: origin.y)
        }
        .accessibilityIdentifier("nativeEditor.slashMenu.atCaret")
    }
}
