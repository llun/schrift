import SwiftUI

enum IconButtonVariant {
    case ghost
    case soft
    case outline
}

enum IconButtonColor {
    case neutral
    case brand
    case danger
}

struct IconButtonStyleHex: Equatable {
    let backgroundLightHex: UInt32?
    let backgroundDarkHex: UInt32?
    let foregroundLightHex: UInt32
    let foregroundDarkHex: UInt32
    let borderLightHex: UInt32?
    let borderDarkHex: UInt32?
}

enum IconButtonStyleResolver {
    // Disabled is driven by view-level opacity (matching the reference), so the
    // resolver keeps each variant's own colors.
    static func style(
        variant: IconButtonVariant, color: IconButtonColor, isDisabled: Bool = false, theme: AppTheme = .white
    )
        -> IconButtonStyleHex
    {
        let light = DocsPalette(theme: theme, isDark: false)
        let dark = DocsPalette(theme: theme, isDark: true)
        let foregroundLightHex: UInt32
        let foregroundDarkHex: UInt32
        let softLightHex: UInt32
        let softDarkHex: UInt32

        switch color {
        case .neutral:
            foregroundLightHex = light.textSecondary
            foregroundDarkHex = dark.textSecondary
            softLightHex = light.surfaceMuted
            softDarkHex = dark.surfaceMuted
        case .brand:
            // Reference IconButton brand hue is --text-brand.
            foregroundLightHex = light.textBrand
            foregroundDarkHex = dark.textBrand
            softLightHex = light.brandFillSoft
            softDarkHex = dark.brandFillSoft
        case .danger:
            foregroundLightHex = light.danger
            foregroundDarkHex = dark.danger
            softLightHex = light.dangerSoft
            softDarkHex = dark.dangerSoft
        }

        switch variant {
        case .ghost:
            return IconButtonStyleHex(
                backgroundLightHex: nil, backgroundDarkHex: nil,
                foregroundLightHex: foregroundLightHex, foregroundDarkHex: foregroundDarkHex,
                borderLightHex: nil, borderDarkHex: nil)
        case .soft:
            return IconButtonStyleHex(
                backgroundLightHex: softLightHex, backgroundDarkHex: softDarkHex,
                foregroundLightHex: foregroundLightHex, foregroundDarkHex: foregroundDarkHex,
                borderLightHex: nil, borderDarkHex: nil)
        case .outline:
            // Reference outline = raised surface fill + neutral hairline border + ink glyph.
            return IconButtonStyleHex(
                backgroundLightHex: light.surfaceRaised, backgroundDarkHex: dark.surfaceRaised,
                foregroundLightHex: foregroundLightHex, foregroundDarkHex: foregroundDarkHex,
                borderLightHex: light.borderDefault, borderDarkHex: dark.borderDefault)
        }
    }
}

/// What an icon button paints under the Mac pointer: the muted surface on ghost and outline
/// buttons, a light shade over a soft button that is already muted.
enum ControlHoverFill: Equatable {
    case muted
    case shade
}

extension IconButtonStyleResolver {
    /// Nil when the pointer is away or the button is disabled, so a button disabled under a
    /// resting pointer drops its hover fill at once.
    static func hoverFill(variant: IconButtonVariant, isHovered: Bool, isDisabled: Bool) -> ControlHoverFill? {
        guard isHovered, !isDisabled else { return nil }
        return variant == .soft ? .shade : .muted
    }
}

extension View {
    /// Tracks the pointer over the control on Mac only; elsewhere `isHovered` stays false.
    func macHover(_ isHovered: Binding<Bool>) -> some View {
        onHover { hovering in
            isHovered.wrappedValue = DocsPlatform.isMac && hovering
        }
    }
}

enum IconButtonSize {
    case small
    case medium
    case large

    /// All sizes share one circular control (`DocsSpacing.controlHeight`); the size axis changes
    /// the glyph only.
    var box: CGFloat { DocsSpacing.controlHeight }

    /// Glyph point size.
    var glyph: CGFloat { glyph(mac: DocsPlatform.isMac) }

    func glyph(mac: Bool) -> CGFloat {
        switch self {
        case .small: return mac ? 16 : 20
        case .medium: return mac ? 18 : 24
        case .large: return mac ? 20 : 26
        }
    }
}

struct IconButton: View {
    @Environment(\.docsTheme) private var theme
    let icon: MaterialIcon
    let label: String
    var variant: IconButtonVariant = .ghost
    var color: IconButtonColor = .neutral
    var size: IconButtonSize = .medium
    var filled: Bool = false
    var isDisabled: Bool = false
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let style = IconButtonStyleResolver.style(variant: variant, color: color, isDisabled: isDisabled, theme: theme)
        let hover = IconButtonStyleResolver.hoverFill(variant: variant, isHovered: isHovered, isDisabled: isDisabled)
        Button(action: action) {
            // A fixed glyph stays centered inside the circular control at every
            // text size. VoiceOver reads the control's explicit label.
            MaterialSymbol(icon, size: size.glyph, fill: filled, scales: false)
                .frame(width: size.box, height: size.box)
                .foregroundStyle(Color(lightHex: style.foregroundLightHex, darkHex: style.foregroundDarkHex))
                .background(
                    hover == .muted
                        ? theme.colors.surfaceMuted
                        : Color(lightHex: style.backgroundLightHex, darkHex: style.backgroundDarkHex) ?? .clear
                )
                .overlay(hover == .shade ? theme.colors.textPrimary.opacity(0.06) : .clear)
                .overlay(
                    Circle()
                        .strokeBorder(
                            Color(lightHex: style.borderLightHex, darkHex: style.borderDarkHex) ?? .clear,
                            lineWidth: style.borderLightHex == nil ? 0 : 1)
                )
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(isDisabled ? 0.4 : 1)
        .disabled(isDisabled)
        .macHover($isHovered)
        .accessibilityLabel(label)
        // Voice Control matches the same words the control announces.
        .accessibilityInputLabels([label])
        .help(label)
    }
}

private struct IconButtonPreview: View {
    @Environment(\.docsTheme) private var theme
    var body: some View {
        VStack(spacing: DocsSpacing.spaceSM) {
            ForEach([IconButtonSize.small, .medium, .large], id: \.self) { size in
                HStack(spacing: DocsSpacing.spaceSM) {
                    IconButton(icon: .search, label: "Search", size: size, action: {})
                    IconButton(icon: .add, label: "Add", variant: .soft, color: .brand, size: size, action: {})
                    IconButton(
                        icon: .delete, label: "Delete", variant: .outline, color: .danger, size: size, action: {})
                    IconButton(icon: .more_horiz, label: "More", size: size, isDisabled: true, action: {})
                }
            }
        }
        .padding()
    }
}

#Preview("Light") { IconButtonPreview().preferredColorScheme(.light) }
#Preview("Dark") { IconButtonPreview().preferredColorScheme(.dark) }
