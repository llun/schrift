import SwiftUI

enum ButtonVariant {
    case primary
    case secondary
    case tertiary
    case outline
}

enum ButtonColor {
    case brand
    case neutral
    case danger
}

struct ButtonStyleHex: Equatable {
    let backgroundLightHex: UInt32?
    let backgroundDarkHex: UInt32?
    let foregroundLightHex: UInt32
    let foregroundDarkHex: UInt32
    let borderLightHex: UInt32?
    let borderDarkHex: UInt32?
}

enum ButtonStyleResolver {
    /// Only the ghost (tertiary) button changes under the Mac pointer; the others already read as
    /// buttons. A disabled button never does, even while the pointer rests on it.
    static func paintsHover(variant: ButtonVariant, isHovered: Bool, isDisabled: Bool) -> Bool {
        isHovered && !isDisabled && variant == .tertiary
    }

    // The disabled look is driven purely by lowering opacity at the view level
    // (matching the reference), so the resolver keeps each variant's own colors.
    static func style(variant: ButtonVariant, color: ButtonColor, isDisabled: Bool = false, theme: AppTheme = .white)
        -> ButtonStyleHex
    {
        let light = DocsPalette(theme: theme, isDark: false)
        let dark = DocsPalette(theme: theme, isDark: true)
        let fillLightHex: UInt32
        let fillDarkHex: UInt32
        let softLightHex: UInt32
        let softDarkHex: UInt32
        let onFillLightHex: UInt32
        let onFillDarkHex: UInt32
        let softForegroundLightHex: UInt32
        let softForegroundDarkHex: UInt32

        switch color {
        case .brand:
            fillLightHex = light.brandFill
            fillDarkHex = dark.brandFill
            softLightHex = light.brandFillSoft
            softDarkHex = dark.brandFillSoft
            onFillLightHex = light.textOnFill
            onFillDarkHex = dark.textOnFill
            // Reference Button hues use --text-brand as the ink for soft/ghost/outline.
            softForegroundLightHex = light.textBrand
            softForegroundDarkHex = dark.textBrand
        case .neutral:
            fillLightHex = light.textPrimary
            fillDarkHex = dark.textPrimary
            softLightHex = light.surfaceMuted
            softDarkHex = dark.surfaceMuted
            onFillLightHex = light.textOnFill
            onFillDarkHex = dark.textOnFill
            softForegroundLightHex = light.textPrimary
            softForegroundDarkHex = dark.textPrimary
        case .danger:
            fillLightHex = light.danger
            fillDarkHex = dark.danger
            softLightHex = light.dangerSoft
            softDarkHex = dark.dangerSoft
            onFillLightHex = light.textOnFill
            onFillDarkHex = dark.textOnFill
            softForegroundLightHex = light.danger
            softForegroundDarkHex = dark.danger
        }

        switch variant {
        case .primary:
            return ButtonStyleHex(
                backgroundLightHex: fillLightHex, backgroundDarkHex: fillDarkHex,
                foregroundLightHex: onFillLightHex, foregroundDarkHex: onFillDarkHex,
                borderLightHex: nil, borderDarkHex: nil)
        case .secondary:
            return ButtonStyleHex(
                backgroundLightHex: softLightHex, backgroundDarkHex: softDarkHex,
                foregroundLightHex: softForegroundLightHex, foregroundDarkHex: softForegroundDarkHex,
                borderLightHex: nil, borderDarkHex: nil)
        case .tertiary:
            return ButtonStyleHex(
                backgroundLightHex: nil, backgroundDarkHex: nil,
                foregroundLightHex: softForegroundLightHex, foregroundDarkHex: softForegroundDarkHex,
                borderLightHex: nil, borderDarkHex: nil)
        case .outline:
            // Reference outline = raised surface fill + neutral hairline border + ink label.
            return ButtonStyleHex(
                backgroundLightHex: light.surfaceRaised, backgroundDarkHex: dark.surfaceRaised,
                foregroundLightHex: softForegroundLightHex, foregroundDarkHex: softForegroundDarkHex,
                borderLightHex: light.borderDefault, borderDarkHex: dark.borderDefault)
        }
    }
}

enum ButtonSize {
    case small
    case medium
    case large

    var height: CGFloat { DocsSpacing.controlHeight }

    var horizontalPadding: CGFloat {
        switch self {
        case .small: return 12
        case .medium: return 16
        case .large: return 22
        }
    }

    /// Mac labels are 15pt at every size, a step above the Mac's regular 13pt control text.
    var fontSize: CGFloat { fontSize(mac: DocsPlatform.isMac) }

    func fontSize(mac: Bool) -> CGFloat {
        if mac { return 15 }
        switch self {
        case .small: return 13
        case .medium: return 14
        case .large: return 16
        }
    }

    /// The Dynamic Type ramp each label scales on. The reference sizes are the
    /// handoff's own (13/14/16), which do not all sit on the HIG ramp — `medium`
    /// at 14pt has no matching text style — so the label keeps its exact size
    /// and rides the nearest style for scaling.
    var textStyle: Font.TextStyle {
        switch self {
        case .small: return .footnote
        case .medium: return .subheadline
        case .large: return .callout
        }
    }

    /// Leading-glyph point size — distinct from (and larger than) the label,
    /// matching the reference `iconSize` per size at weight 500.
    var iconSize: CGFloat { iconSize(mac: DocsPlatform.isMac) }

    func iconSize(mac: Bool) -> CGFloat {
        if mac { return 18 }
        switch self {
        case .small: return 18
        case .medium: return 20
        case .large: return 22
        }
    }

    /// Icon-to-label gap (reference `gap` per size).
    var iconGap: CGFloat {
        switch self {
        case .small: return DocsSpacing.space2xs
        case .medium, .large: return DocsSpacing.spaceXS
        }
    }
}

struct DocsButton: View {
    @Environment(\.docsTheme) private var theme
    let title: String
    var variant: ButtonVariant = .primary
    var color: ButtonColor = .brand
    var size: ButtonSize = .medium
    var icon: MaterialIcon? = nil
    var fullWidth: Bool = false
    var pill: Bool = false
    var isDisabled: Bool = false
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let style = ButtonStyleResolver.style(variant: variant, color: color, isDisabled: isDisabled, theme: theme)
        let hoverFill = ButtonStyleResolver.paintsHover(variant: variant, isHovered: isHovered, isDisabled: isDisabled)
        Button(action: action) {
            HStack(spacing: size.iconGap) {
                if let icon {
                    MaterialSymbol(icon, size: size.iconSize)
                }
                Text(title)
                    .docsScaledFont(size: size.fontSize, weight: .semibold, relativeTo: size.textStyle)
            }
            .padding(.horizontal, size.horizontalPadding)
            .frame(minHeight: size.height)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .foregroundStyle(Color(lightHex: style.foregroundLightHex, darkHex: style.foregroundDarkHex))
            .background(
                hoverFill
                    ? theme.colors.surfaceMuted
                    : Color(lightHex: style.backgroundLightHex, darkHex: style.backgroundDarkHex) ?? .clear
            )
            .overlay(
                RoundedRectangle(cornerRadius: pill ? DocsRadius.pill : DocsRadius.sm)
                    .strokeBorder(
                        Color(lightHex: style.borderLightHex, darkHex: style.borderDarkHex) ?? .clear,
                        lineWidth: style.borderLightHex == nil ? 0 : 1
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: pill ? DocsRadius.pill : DocsRadius.sm))
            .contentShape(Rectangle())
        }
        .withoutMacButtonBezel()
        .opacity(isDisabled ? 0.4 : 1)
        .disabled(isDisabled)
        .macHover($isHovered)
    }
}

extension View {
    /// The Mac idiom draws a grey bezel behind every `.automatic` button, under the design
    /// system's own fills (DocsButton, icon buttons). Borderless is what iOS already resolves
    /// those buttons to, so iOS is untouched; buttons with an explicit style keep it.
    /// `SchriftApp` sets it for the window, but a sheet does not inherit it, so the shared
    /// components that appear in sheets set it themselves.
    @ViewBuilder func withoutMacButtonBezel() -> some View {
        #if targetEnvironment(macCatalyst)
            buttonStyle(.borderless)
        #else
            self
        #endif
    }
}

#Preview {
    VStack(spacing: DocsSpacing.spaceSM) {
        DocsButton(title: "Primary", variant: .primary, color: .brand, action: {})
        DocsButton(title: "Secondary", variant: .secondary, color: .brand, action: {})
        DocsButton(title: "Tertiary", variant: .tertiary, color: .brand, action: {})
        DocsButton(title: "Outline", variant: .outline, color: .brand, action: {})
        DocsButton(title: "Danger", variant: .primary, color: .danger, action: {})
        DocsButton(title: "Disabled", variant: .primary, color: .brand, isDisabled: true, action: {})
    }
    .padding()
}
