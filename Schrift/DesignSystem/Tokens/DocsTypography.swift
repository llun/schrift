import CoreText
import SwiftUI
import UIKit

/// A type token: the point size and weight the handoff specifies, plus the
/// Dynamic Type ramp it rides.
///
/// The handoff's iOS sizes are the HIG defaults at the Large content size, so
/// every token maps 1:1 onto a system text style (34 → `.largeTitle`, 28 →
/// `.title`, 22 → `.title2`, 17 → `.headline`/`.body`, 16 → `.callout`, 15 →
/// `.subheadline`, 13 → `.footnote`, 12 → `.caption`). That is what lets the app
/// scale with the user's text-size setting while looking byte-identical to the
/// handoff at the default size. `size` remains the reference value — it is what
/// tracking is derived from and what the UIKit editor scales from.
struct TypographySpec: Equatable {
    let size: CGFloat
    let weight: Font.Weight
    /// The system text style this token scales with.
    let textStyle: Font.TextStyle
}

enum DocsTypographySpec {
    static let largeTitle = TypographySpec(size: documentSize(34), weight: .bold, textStyle: .largeTitle)
    static let title1 = TypographySpec(size: documentSize(28), weight: .bold, textStyle: .title)
    static let title2 = TypographySpec(size: documentSize(22), weight: .bold, textStyle: .title2)
    static let headline = TypographySpec(size: documentSize(17), weight: .semibold, textStyle: .headline)
    static let body = TypographySpec(size: documentSize(17), weight: .regular, textStyle: .body)
    static let callout = TypographySpec(size: documentSize(16), weight: .regular, textStyle: .callout)
    static let subhead = TypographySpec(size: documentSize(15), weight: .regular, textStyle: .subheadline)
    static let footnote = TypographySpec(size: documentSize(13), weight: .regular, textStyle: .footnote)
    static let caption = TypographySpec(size: documentSize(12), weight: .regular, textStyle: .caption)
    static let code = TypographySpec(size: documentSize(15), weight: .regular, textStyle: .subheadline)

    /// The Mac draws document text about 15% larger than the handoff's iOS sizes, so a page reads
    /// at a comfortable size on a desktop display; iPhone and iPad keep the handoff's sizes.
    static let macDocumentScale: CGFloat = 1.15

    static func documentSize(_ size: CGFloat, mac: Bool = DocsPlatform.isMac) -> CGFloat {
        mac ? (size * macDocumentScale).rounded() : size
    }

    /// The Mac's app chrome (sidebar, sheets, toolbars, controls): one step above the Mac's own
    /// text-style sizes (body 13 → 15), as the Mac's text styles read small beside the page.
    static func macChromeSize(_ textStyle: Font.TextStyle) -> CGFloat {
        switch textStyle {
        case .largeTitle: 30
        case .title: 26
        case .title2: 20
        case .title3: 18
        case .headline, .body: 15
        case .callout: 14
        case .subheadline: 13
        case .footnote, .caption: 12
        case .caption2: 11
        @unknown default: 15
        }
    }
}

/// Letter-spacing scale (`--tracking-*`), expressed as an em fraction.
/// Apply with `.docsTracking(spec, DocsTracking.tight)` so the spacing scales
/// with the text it belongs to.
enum DocsTracking {
    static let tight: CGFloat = -0.02
    static let wide: CGFloat = 0.01
    /// Uppercase screen "eyebrow" section labels (`letter-spacing: 0.05em`).
    static let eyebrow: CGFloat = 0.05
    /// Grouped-list card headers (`letter-spacing: 0.04em`).
    static let groupedHeader: CGFloat = 0.04
}

enum DocsFont {
    static let largeTitle = font(DocsTypographySpec.largeTitle)
    static let title1 = font(DocsTypographySpec.title1)
    static let title2 = font(DocsTypographySpec.title2)
    static let headline = font(DocsTypographySpec.headline)
    static let body = font(DocsTypographySpec.body)
    static let callout = font(DocsTypographySpec.callout)
    static let subhead = font(DocsTypographySpec.subhead)
    static let footnote = font(DocsTypographySpec.footnote)
    static let caption = font(DocsTypographySpec.caption)
    static let code = font(DocsTypographySpec.code, design: .monospaced)

    private static func font(_ spec: TypographySpec, design: Font.Design? = nil) -> Font {
        // The Mac's sizes are off its text-style ramp, so they are scaled through the style's metrics
        // (at launch, as these are static) rather than drawn at a fixed size.
        if DocsPlatform.isMac {
            let size = UIFontMetrics(forTextStyle: uiFontTextStyle(for: spec.textStyle)).scaledValue(
                for: DocsTypographySpec.macChromeSize(spec.textStyle))
            return .system(size: size, weight: spec.weight, design: design)
        }
        return .system(spec.textStyle, design: design, weight: spec.weight)
    }
}

/// Fonts for document content: the title, prose, tables, columns and cards.
///
/// The face is Charter, which ships with iOS and macOS; the system font is the fallback when the
/// family is unavailable. Sizes are unchanged: iPhone and iPad scale the token's reference size
/// through its text style, and the Mac draws the token's own size (body 20, H1 32) — Mac text
/// styles are Mac-sized (body 13, title 22) while the editor draws prose at `spec.size`, so a page
/// built from text styles mixed two scales and its title came out smaller than its own H1. App
/// chrome (sidebar, sheets, toolbars) keeps `DocsFont`, which stays SF Pro.
enum DocsDocumentFont {
    /// The document face. Charter's faces are `Charter-Roman`, `-Bold`, `-Italic`, `-BoldItalic`,
    /// and under Bold Text `-Black` and `-BlackItalic` (falling back to Bold when unavailable).
    static let familyName = "Charter"

    /// The size and legibility weight are arguments, as in `scaledUIFont`, so the reading page
    /// tracks Dynamic Type and Bold Text alongside the editor's prose; views pass the
    /// environment's via `.documentFont`.
    static func font(
        _ spec: TypographySpec, design: Font.Design? = nil, italic: Bool = false, bold: Bool = false,
        dynamicTypeSize: DynamicTypeSize = .large, legibilityWeight: LegibilityWeight? = nil,
        mac: Bool = DocsPlatform.isMac
    ) -> Font {
        let traits = uiTraitCollection(dynamicTypeSize: dynamicTypeSize, legibilityWeight: legibilityWeight)
        // Code and inline code stay monospaced, on the system's monospaced face. Italic and the
        // stepped-up Bold Text weights go through `uiFont` so SwiftUI and UIKit stay identical.
        if design != nil {
            if italic || legibilityWeight == .bold {
                return Font(uiFont(spec, design: design, italic: italic, bold: bold, compatibleWith: traits))
            }
            let weight: Font.Weight = bold ? .bold : spec.weight
            guard mac else { return .system(spec.textStyle, design: design, weight: weight) }
            return .system(
                size: UIFontMetrics(forTextStyle: uiFontTextStyle(for: spec.textStyle)).scaledValue(
                    for: spec.size, compatibleWith: traits),
                weight: weight, design: design)
        }
        return Font(uiFont(spec, italic: italic, bold: bold, compatibleWith: traits))
    }

    /// The UIKit twin, scaled through the token's text style.
    static func uiFont(
        _ spec: TypographySpec, design: Font.Design? = nil, italic: Bool = false, bold: Bool = false,
        compatibleWith traits: UITraitCollection? = nil
    ) -> UIFont {
        let legibilityWeight = traits?.legibilityWeight ?? .regular
        let base: UIFont
        if design == .monospaced {
            let weight = bold ? UIFont.Weight.bold : uiFontWeight(spec.weight)
            base = monospacedFace(
                ofSize: spec.size, weight: weight, italic: italic, legibilityWeight: legibilityWeight)
        } else {
            base = face(spec, italic: italic, bold: bold, legibilityWeight: legibilityWeight)
        }
        return UIFontMetrics(forTextStyle: uiFontTextStyle(for: spec.textStyle))
            .scaledFont(for: base, compatibleWith: traits)
    }

    /// Monospaced face at an explicit point size, stepped heavier under Bold Text
    /// (regular → semibold, bold → heavy).
    static func monospacedFace(
        ofSize size: CGFloat, weight authored: UIFont.Weight = .regular, italic: Bool = false,
        legibilityWeight: UILegibilityWeight = .regular
    ) -> UIFont {
        let weight: UIFont.Weight =
            legibilityWeight == .bold
            ? ((authored == .bold || authored == .semibold) ? .heavy : .semibold)
            : authored
        let mono = UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        return italic ? italicised(mono) : mono
    }

    /// The document face at a token's reference size: Charter, or the system font when the family
    /// is unavailable. Bold and italic resolve to Charter's own faces through the descriptor, so a
    /// bold or italic run never gets a synthesised slant. With Bold Text on, regular steps to Bold
    /// and Bold/headings step to Black (falling back to Bold when a family has no Black face).
    static func face(
        _ spec: TypographySpec, italic: Bool = false, bold: Bool = false,
        legibilityWeight: UILegibilityWeight = .regular, family: String = familyName
    ) -> UIFont {
        let authoredWeight = bold ? UIFont.Weight.bold : uiFontWeight(spec.weight)
        let authoredBold = authoredWeight == .bold || authoredWeight == .semibold
        let boldText = legibilityWeight == .bold
        if authoredBold, boldText {
            let blackName = "\(family)-\(italic ? "BlackItalic" : "Black")"
            if let black = UIFont(name: blackName, size: spec.size), black.familyName == family {
                return black
            }
        }
        var traits: UIFontDescriptor.SymbolicTraits = []
        if authoredBold || boldText { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        let base = UIFontDescriptor(fontAttributes: [.family: family])
        if let descriptor = traits.isEmpty ? base : base.withSymbolicTraits(traits) {
            let font = UIFont(descriptor: descriptor, size: spec.size)
            if font.familyName == family { return font }
        }
        let fallbackWeight: UIFont.Weight = boldText ? (authoredBold ? .heavy : .bold) : authoredWeight
        return systemFace(spec, weight: fallbackWeight, italic: italic)
    }

    /// Regular document face at an explicit point size, with tabular figures requested through the
    /// descriptor when supported so numbered-list markers stay in Charter at the same size.
    static func monospacedDigitFace(
        ofSize size: CGFloat, legibilityWeight: UILegibilityWeight = .regular, family: String = familyName
    ) -> UIFont {
        let base = face(
            TypographySpec(size: size, weight: .regular, textStyle: .body),
            legibilityWeight: legibilityWeight, family: family)
        let tabular = base.fontDescriptor.addingAttributes([
            .featureSettings: [
                [
                    UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                    UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
                ]
            ]
        ])
        let font = UIFont(descriptor: tabular, size: size)
        return font.familyName == base.familyName ? font : base
    }

    private static func systemFace(_ spec: TypographySpec, weight: UIFont.Weight, italic: Bool) -> UIFont {
        let system = UIFont.systemFont(ofSize: spec.size, weight: weight)
        return italic ? italicised(system) : system
    }

    /// The same font with the italic trait, or the font itself when the face has no italic.
    private static func italicised(_ font: UIFont) -> UIFont {
        let traits = font.fontDescriptor.symbolicTraits.union(.traitItalic)
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}

/// The UIKit twin of the weights the typography table actually uses.
///
/// Deliberately not exhaustive over `Font.Weight` (which is not enumerable): anything outside the
/// table falls back to `.regular`, which is what a token with no weight would draw as anyway.
func uiFontWeight(_ weight: Font.Weight) -> UIFont.Weight {
    switch weight {
    case .bold: return .bold
    case .semibold: return .semibold
    case .medium: return .medium
    default: return .regular
    }
}

/// The UIKit twin of `TypographySpec.textStyle`, for the block editor's
/// `UITextView`s — the one place the app builds fonts through UIKit rather than
/// SwiftUI. Pure so the mapping is testable without a view.
func uiFontTextStyle(for textStyle: Font.TextStyle) -> UIFont.TextStyle {
    switch textStyle {
    case .largeTitle: .largeTitle
    case .title: .title1
    case .title2: .title2
    case .title3: .title3
    case .headline: .headline
    case .subheadline: .subheadline
    case .body: .body
    case .callout: .callout
    case .footnote: .footnote
    case .caption: .caption1
    case .caption2: .caption2
    @unknown default: .body
    }
}

/// The UIKit twin of a SwiftUI `DynamicTypeSize`.
///
/// Needed because the block editor's fonts are scaled through `UIFontMetrics`,
/// which speaks `UIContentSizeCategory`, while the size itself arrives from the
/// SwiftUI environment.
func uiContentSizeCategory(for dynamicTypeSize: DynamicTypeSize) -> UIContentSizeCategory {
    switch dynamicTypeSize {
    case .xSmall: .extraSmall
    case .small: .small
    case .medium: .medium
    case .large: .large
    case .xLarge: .extraLarge
    case .xxLarge: .extraExtraLarge
    case .xxxLarge: .extraExtraExtraLarge
    case .accessibility1: .accessibilityMedium
    case .accessibility2: .accessibilityLarge
    case .accessibility3: .accessibilityExtraLarge
    case .accessibility4: .accessibilityExtraExtraLarge
    case .accessibility5: .accessibilityExtraExtraExtraLarge
    @unknown default: .large
    }
}

/// The UIKit twin of a SwiftUI `LegibilityWeight`.
func uiLegibilityWeight(for legibilityWeight: LegibilityWeight?) -> UILegibilityWeight {
    legibilityWeight == .bold ? .bold : .regular
}

/// Builds a `UITraitCollection` carrying both Dynamic Type size and Bold Text weight.
func uiTraitCollection(
    contentSize: UIContentSizeCategory, legibilityWeight: UILegibilityWeight = .regular
) -> UITraitCollection {
    UITraitCollection {
        $0.preferredContentSizeCategory = contentSize
        $0.legibilityWeight = legibilityWeight
    }
}

/// Builds a `UITraitCollection` carrying SwiftUI's Dynamic Type size and Bold Text weight.
func uiTraitCollection(
    dynamicTypeSize: DynamicTypeSize, legibilityWeight: LegibilityWeight? = nil
) -> UITraitCollection {
    uiTraitCollection(
        contentSize: uiContentSizeCategory(for: dynamicTypeSize),
        legibilityWeight: uiLegibilityWeight(for: legibilityWeight))
}

/// Scales a UIKit font built at a token's reference size to the given text size,
/// so text in the block editor tracks Dynamic Type like every SwiftUI label does.
///
/// The size is an explicit argument rather than read from the ambient trait
/// collection: the caller is a SwiftUI view, and passing the environment value
/// in is both what makes this a pure function of its inputs and what tells
/// SwiftUI the view depends on it — a `UIFont` is baked in when the body runs,
/// so without that dependency the editor would keep rendering at a stale size.
func scaledUIFont(_ font: UIFont, for spec: TypographySpec, dynamicTypeSize: DynamicTypeSize = .large) -> UIFont {
    UIFontMetrics(forTextStyle: uiFontTextStyle(for: spec.textStyle))
        .scaledFont(
            for: font,
            compatibleWith: UITraitCollection(
                preferredContentSizeCategory: uiContentSizeCategory(for: dynamicTypeSize)))
}

extension View {
    /// `DocsDocumentFont.font` at the environment's text size.
    func documentFont(_ spec: TypographySpec, design: Font.Design? = nil) -> some View {
        modifier(DocumentFontModifier(spec: spec, design: design))
    }

    /// Letter-spacing for a token, scaled with the text it decorates.
    ///
    /// `.tracking` takes points, so a fixed value drifts visibly once the text
    /// itself grows — an eyebrow label at an accessibility size would end up
    /// far too tight.
    func docsTracking(_ spec: TypographySpec, _ ratio: CGFloat) -> some View {
        modifier(ScaledTracking(base: spec.size * ratio, textStyle: spec.textStyle))
    }

    /// A font at an exact point size that still scales with Dynamic Type.
    ///
    /// Reach for this only where the handoff specifies a size that is *not* on
    /// the HIG ramp and so has no `DocsFont` token — the 14pt medium button
    /// label is the motivating case. Everywhere else use `DocsFont.*`, which
    /// rides a text style directly.
    func docsScaledFont(size: CGFloat, weight: Font.Weight, relativeTo textStyle: Font.TextStyle) -> some View {
        modifier(ScaledSystemFont(size: size, weight: weight, textStyle: textStyle))
    }
}

private struct ScaledTracking: ViewModifier {
    @ScaledMetric private var amount: CGFloat

    init(base: CGFloat, textStyle: Font.TextStyle) {
        _amount = ScaledMetric(wrappedValue: base, relativeTo: textStyle)
    }

    func body(content: Content) -> some View {
        content.tracking(amount)
    }
}

private struct ScaledSystemFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight, textStyle: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: textStyle)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

private struct DocumentFontModifier: ViewModifier {
    let spec: TypographySpec
    let design: Font.Design?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight

    func body(content: Content) -> some View {
        content.font(
            DocsDocumentFont.font(
                spec, design: design, dynamicTypeSize: dynamicTypeSize, legibilityWeight: legibilityWeight))
    }
}
