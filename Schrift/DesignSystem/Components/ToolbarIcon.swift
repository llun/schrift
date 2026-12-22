import SwiftUI

/// A template image keeps a native toolbar action icon-sized. Text glyph labels
/// make the system allocate a wider glass surface even with a circular border.
struct ToolbarIcon: View {
    let icon: MaterialIcon
    var filled: Bool = false
    /// Turn the glyph round. The bundled font subset has no `arrow_forward`, so Forward is the
    /// Back chevron mirrored rather than a second icon family.
    var flipped: Bool = false

    init(_ icon: MaterialIcon, filled: Bool = false, flipped: Bool = false) {
        self.icon = icon
        self.filled = filled
        self.flipped = flipped
    }

    /// The Mac's title bar draws a smaller glyph in a 32pt circle; iPhone and iPad keep
    /// the 24pt one.
    private var glyphSize: CGFloat { DocsPlatform.isMac ? 18 : 24 }

    var body: some View {
        Image(uiImage: icon.uiImage(pointSize: glyphSize, fill: filled, square: true) ?? UIImage())
            .scaleEffect(x: flipped ? -1 : 1)
            .frame(width: glyphSize, height: glyphSize)
            .macTitleBarCircle()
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
        if DocsPlatform.isMac {
            content
                .buttonStyle(.plain)
                .foregroundStyle(
                    usesNeutralToolbarTint(isMac: true, isSelected: isSelected)
                        ? theme.colors.textSecondary : theme.colors.textBrand)
        } else {
            content
        }
    }
}

extension View {
    /// The Mac title bar's round glass, drawn by the app: the system stretches a hosted button's
    /// glass into a pill, and its native buttons (`.buttonStyle(.automatic)`) crash AppKit's
    /// toolbar layout when documents change quickly. Pair with `macTitleBarItem()`.
    @ViewBuilder func macTitleBarCircle() -> some View {
        if DocsPlatform.isMac {
            frame(width: 32, height: 32)
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(.circle)
        } else {
            self
        }
    }
}

extension ToolbarContent {
    /// Drops the system's glass behind an item that draws its own (`macTitleBarCircle`) or none.
    @ToolbarContentBuilder func macTitleBarItem() -> some ToolbarContent {
        #if targetEnvironment(macCatalyst)
            sharedBackgroundVisibility(.hidden)
        #else
            self
        #endif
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
