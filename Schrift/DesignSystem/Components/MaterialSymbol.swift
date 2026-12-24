import SwiftUI

/// Resolves the bundled Material Symbols font. Kept separate from the view so the
/// FILL-axis handling is testable and reused by any UIKit call site.
enum MaterialSymbolFont {
    /// PostScript name of the bundled subset (registered via `UIAppFonts`).
    static let postScriptName = "MaterialSymbolsOutlined-Regular"

    /// The `FILL` variable-font axis identifier — the four-char code `F I L L`.
    /// Setting it to 1 renders the filled variant (selected tab, pinned, emphasis
    /// — matching the handoff's `FILL 1` active state); 0 is the default outline.
    private static let fillAxis = 0x46_49_4C_4C

    static func uiFont(size: CGFloat, fill: Bool) -> UIFont {
        let base = UIFont(name: postScriptName, size: size) ?? .systemFont(ofSize: size)
        guard fill else { return base }
        let descriptor = base.fontDescriptor.addingAttributes([
            UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [fillAxis: 1]
        ])
        return UIFont(descriptor: descriptor, size: size)
    }
}

extension MaterialIcon {
    /// Renders the glyph to a tintable template `UIImage` for UIKit call sites
    /// (e.g. `UIMenu`/`UIAction` in the block editor's link menu), where a
    /// SwiftUI view can't be used.
    /// `square` centres the glyph on a square canvas as tall as its line box (so nothing clips): the glyph's line box is taller
    /// than it is wide, and a toolbar wraps its circular bezel around the image's own size.
    ///
    /// Drawn once per size: the editor asks for the same few on every frame of a scroll.
    func uiImage(pointSize: CGFloat, fill: Bool = false, square: Bool = false) -> UIImage? {
        let key = "\(character)|\(pointSize)|\(fill)|\(square)" as NSString
        if let image = Self.drawnImages.object(forKey: key) { return image }
        guard let image = drawImage(pointSize: pointSize, fill: fill, square: square) else { return nil }
        Self.drawnImages.setObject(image, forKey: key)
        return image
    }

    /// `NSCache` is thread-safe; the compiler cannot see it.
    nonisolated(unsafe) private static let drawnImages = NSCache<NSString, UIImage>()

    private func drawImage(pointSize: CGFloat, fill: Bool, square: Bool) -> UIImage? {
        let font = MaterialSymbolFont.uiFont(size: pointSize, fill: fill)
        let attributed = NSAttributedString(
            string: String(character), attributes: [.font: font, .foregroundColor: UIColor.label])
        let size = attributed.size()
        guard size.width > 0, size.height > 0 else { return nil }
        let side = max(size.width, size.height)
        let canvas = square ? CGSize(width: side, height: side) : size
        let image = UIGraphicsImageRenderer(size: canvas).image { _ in
            attributed.draw(at: CGPoint(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2))
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    /// The glyph as a SwiftUI `Image`, for the labels whose icon must be a template `UIImage`:
    /// a menu row (a SwiftUI `Menu` on the Mac is a `UIMenu`, which draws images and not
    /// `Text` glyphs). Everywhere else `MaterialSymbol` is the view.
    func templateImage(pointSize: CGFloat, fill: Bool = false) -> Image {
        Image(uiImage: uiImage(pointSize: pointSize, fill: fill) ?? UIImage())
    }
}

/// Renders a Google Material Symbols glyph from the bundled font — the app's icon
/// system, matching the design handoff exactly. `size` is the point size (as an
/// SF Symbol's `.font(.system(size:))` would be); `fill` switches the FILL axis
/// for active/selected states. Tinted by the enclosing `.foregroundStyle`, like
/// any glyph. Marked `accessibilityHidden` because the glyph is a Private-Use-Area
/// character with no spoken text: meaning is always carried by the enclosing
/// control's `.accessibilityLabel` (icon-only buttons) or adjacent text.
///
/// The glyph **scales with Dynamic Type** by default, relative to `.body`, so an
/// icon stays proportionate to the text it sits beside. Pass `scales: false` for
/// the few glyphs that live in a hard-bounded box and would overflow it — the
/// formatting bar's fixed 44pt circles (see `NativeFormattingBar`).
struct MaterialSymbol: View {
    let icon: MaterialIcon
    var fill: Bool = false

    private let referenceSize: CGFloat
    private let scales: Bool
    @ScaledMetric private var scaledSize: CGFloat

    init(
        _ icon: MaterialIcon,
        size: CGFloat = 24,
        fill: Bool = false,
        scales: Bool = true,
        relativeTo textStyle: Font.TextStyle = .body
    ) {
        self.icon = icon
        self.fill = fill
        self.referenceSize = size
        self.scales = scales
        _scaledSize = ScaledMetric(wrappedValue: size, relativeTo: textStyle)
    }

    var body: some View {
        Text(String(icon.character))
            .font(Font(MaterialSymbolFont.uiFont(size: scales ? scaledSize : referenceSize, fill: fill) as CTFont))
            // As text, a glyph scaled past a fixed frame would be cut off; it overflows instead.
            .fixedSize()
            .accessibilityHidden(true)
    }
}

#Preview {
    ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76))], spacing: 16) {
            ForEach(MaterialIcon.allCases, id: \.self) { icon in
                VStack(spacing: 6) {
                    MaterialSymbol(icon, size: 26)
                        .foregroundStyle(DocsColor.textSecondary)
                    Text(icon.rawValue)
                        .font(.system(size: 8))
                        .foregroundStyle(DocsColor.textTertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}
