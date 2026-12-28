import SwiftUI

/// Where a foldable's crease sits in a view, and how layout keeps clear of it.
///
/// The iPhone Duo reports its crease as a `.division` reserved region (iOS 27.1). Folded,
/// there is none; unfolded, a vertical strip runs down the middle of the inner screen.
/// Pure geometry so it is unit-testable on any SDK — only `foldAware` and `foldClearance` touch 27.1 API.
enum FoldLayout {
    /// A crease as seen by one view: its horizontal span, and the view's width it was measured in.
    struct Fold: Equatable {
        var span: ClosedRange<CGFloat>
        var width: CGFloat
    }

    /// The horizontal span of the first vertical fold that crosses a view `width` wide, or
    /// nil. A horizontal crease (a tabletop posture) is ignored: text reads across it fine.
    static func verticalFold(in regions: [CGRect], width: CGFloat) -> ClosedRange<CGFloat>? {
        regions
            .first { $0.height > $0.width && $0.maxX > 0 && $0.minX < width }
            .map { max($0.minX, 0)...min($0.maxX, width) }
    }

    /// Padding that moves content entirely onto the wider side of the fold, so no line of
    /// text or control straddles the crease.
    static func clearance(fold: ClosedRange<CGFloat>, width: CGFloat) -> EdgeInsets {
        let leadingSpace = fold.lowerBound
        let trailingSpace = width - fold.upperBound
        return leadingSpace >= trailingSpace
            ? EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: width - fold.lowerBound)
            : EdgeInsets(top: 0, leading: fold.upperBound, bottom: 0, trailing: 0)
    }

    /// The two sides of a fold, for a screen that puts one part of itself on each.
    struct Panes: Equatable {
        var leading: CGFloat
        /// The crease itself, left empty.
        var gap: CGFloat
        var trailing: CGFloat
    }

    /// Narrower than this, a side holds no readable pane: a window that only touches the crease.
    static let minimumPaneWidth: CGFloat = 320

    /// The panes either side of `fold`, or nil when there is no fold or a side is too narrow.
    static func panes(_ fold: Fold?) -> Panes? {
        guard let fold else { return nil }
        let panes = Panes(
            leading: fold.span.lowerBound, gap: fold.span.upperBound - fold.span.lowerBound,
            trailing: fold.width - fold.span.upperBound)
        return min(panes.leading, panes.trailing) >= minimumPaneWidth ? panes : nil
    }

    /// `clearance` for a screen with panes, which needs it only when a fold leaves no room for them.
    static func paneFallbackClearance(_ fold: Fold?) -> EdgeInsets {
        guard let fold, panes(fold) == nil else { return EdgeInsets() }
        return clearance(fold: fold.span, width: fold.width)
    }
}

extension View {
    /// Reports the vertical fold crossing this view, in its own coordinates. Always nil on
    /// SDKs before iOS 27.1 (CI's Xcode) and on devices that do not fold.
    func foldAware(_ action: @escaping (FoldLayout.Fold?) -> Void) -> some View {
        #if canImport(SwiftUI, _version: 8.0.85)
            return onGeometryChange(for: FoldLayout.Fold?.self) { proxy in
                guard #available(iOS 27.1, *) else { return nil }
                return proxy.verticalFold
            } action: {
                action($0)
            }
        #else
            return self
        #endif
    }

    /// Keeps this view's content on one side of a fold that crosses it.
    func foldClearance() -> some View {
        modifier(FoldClearance())
    }
}

private struct FoldClearance: ViewModifier {
    func body(content: Content) -> some View {
        #if canImport(SwiftUI, _version: 8.0.85)
            if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
                // Read in the layout pass that uses it. Padding kept from the pass before is as wide as the
                // whole detail when the sidebar slides in, and leaves the page no room.
                GeometryReader { proxy in
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .safeAreaPadding(
                            proxy.verticalFold.map { FoldLayout.clearance(fold: $0.span, width: $0.width) }
                                ?? EdgeInsets())
                }
            } else {
                content
            }
        #else
            content
        #endif
    }
}

#if canImport(SwiftUI, _version: 8.0.85)
    @available(iOS 27.1, *)
    extension GeometryProxy {
        // shortcut: reads the first division (active or not) only; a device with two creases would need more.
        fileprivate var verticalFold: FoldLayout.Fold? {
            // A flat-unfolded Duo reports its crease inactive, and the default query drops inactive regions.
            let regions = reservedRegions(kind: .division, options: .includeInactive).map(\.frame)
            return FoldLayout.verticalFold(in: regions, width: size.width).map { .init(span: $0, width: size.width) }
        }
    }
#endif
