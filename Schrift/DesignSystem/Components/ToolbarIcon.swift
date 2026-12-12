import SwiftUI

/// A template image keeps a native toolbar action icon-sized. Text glyph labels
/// make the system allocate a wider glass surface even with a circular border.
struct ToolbarIcon: View {
    let icon: MaterialIcon
    var filled: Bool = false

    init(_ icon: MaterialIcon, filled: Bool = false) {
        self.icon = icon
        self.filled = filled
    }

    /// The Mac's title bar draws a smaller glyph in the system's 32pt circle; iPhone and iPad keep
    /// the 24pt one.
    private var glyphSize: CGFloat { DocsPlatform.isMac ? 18 : 24 }

    var body: some View {
        Image(uiImage: icon.uiImage(pointSize: glyphSize, fill: filled, square: true) ?? UIImage())
            .frame(width: glyphSize, height: glyphSize)
            .accessibilityHidden(true)
    }
}

/// Whether the Mac title bar draws this icon in the neutral chrome tint. iPhone and iPad keep the
/// app's brand tint, and the Mac's selected (Done) state keeps the brand fill.
func usesNeutralToolbarTint(isMac: Bool, isSelected: Bool = false) -> Bool {
    isMac && !isSelected
}

extension View {
    /// The Mac title bar's chrome is neutral; the brand tint stays for the selected (Done) state
    /// and on iPhone and iPad.
    func toolbarIconTint(isSelected: Bool = false) -> some View {
        modifier(ToolbarIconTintModifier(isSelected: isSelected))
    }
}

private struct ToolbarIconTintModifier: ViewModifier {
    @Environment(\.docsTheme) private var theme
    let isSelected: Bool

    func body(content: Content) -> some View {
        if usesNeutralToolbarTint(isMac: DocsPlatform.isMac, isSelected: isSelected) {
            content.tint(theme.colors.textSecondary)
        } else {
            content
        }
    }
}

#Preview("Light") {
    NavigationStack {
        Color.clear.toolbar {
            ToolbarItem {
                Button(action: {}) { ToolbarIcon(.share) }.buttonBorderShape(.circle).accessibilityLabel("Share")
            }
        }
    }
    .preferredColorScheme(.light)
}

#Preview("Dark") {
    NavigationStack {
        Color.clear.toolbar {
            ToolbarItem {
                Button(action: {}) { ToolbarIcon(.share) }.buttonBorderShape(.circle).accessibilityLabel("Share")
            }
        }
    }
    .preferredColorScheme(.dark)
}
