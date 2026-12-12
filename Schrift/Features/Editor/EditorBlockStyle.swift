import SwiftUI
import UIKit

/// How a document block is drawn — the **one** table the editor's two surfaces
/// both read.
///
/// The editor renders the same `[EditorBlock]` twice: as SwiftUI `Text` on the
/// reading surface (`MarkdownBlockView`) and as a UIKit attributed string on the
/// native editor (`AttributedDocumentProjection`). Those are different
/// frameworks with different font and layout APIs, so every value that decides
/// how a block looks lives here once, and each surface converts it into its own
/// framework's types at the very end (`font`/`color` for SwiftUI,
/// `uiFont(dynamicTypeSize:)`/`uiColor` for UIKit). A new block kind, or a
/// changed one, cannot make the two disagree without changing this file.
///
/// Concurrency: pure value code with no annotations, per the project's rule for
/// style resolvers — callable from any isolation domain.

// MARK: - Metrics

/// The measurements the document body is laid out with, shared by both surfaces.
///
/// These are *not* free constants: each was a place the two surfaces disagreed.
/// Keep them here rather than inlining a token at a call site, so a future edit
/// moves both surfaces together.
enum EditorBlockMetrics {
    /// The document body's horizontal page inset.
    ///
    /// `DocsSpacing.gutter`, matching every other screen in the app *and* the
    /// editor's own chrome (the error banner, the formatting bar, the pending
    /// delete notice). The reading surface used to inset its body by
    /// `spaceMD - space4xs` (22pt) — 6pt more than its own error banner, and
    /// 6pt more than the editing canvas, so every line of text re-wrapped and
    /// slid left the instant edit mode opened.
    static let gutter = DocsSpacing.gutter

    /// The vertical gap between two blocks. Reading used 12, editing 6, so a
    /// ten-block document pulled ~54pt upward on the swap.
    static let blockSpacing = DocsSpacing.spaceSM

    // MARK: - Reading rhythm

    /// Line-height multiple for body prose (paragraphs, list items, quotes, callouts).
    static let bodyLineHeightMultiple: CGFloat = 1.4

    /// Line-height multiple for headings (clamped at the font's natural line height).
    static let headingLineHeightMultiple: CGFloat = 1.2

    /// Space above headings by level (H1 40, H2 32, H3+ 24), so a heading sits closer
    /// to what it introduces than to the section above.
    static let heading1SpacingBefore = DocsSpacing.spaceXL
    static let heading2SpacingBefore = DocsSpacing.spaceLG
    static let heading3SpacingBefore = DocsSpacing.spaceMD

    /// Space below any heading, tighter than `blockSpacing`.
    static let headingSpacingAfter = DocsSpacing.spaceXS

    /// Space between consecutive list items, smaller than `blockSpacing` so a list reads
    /// as one group; `blockSpacing` still separates a list from surrounding blocks.
    static let listItemSpacing = DocsSpacing.space3xs

    static func headingSpacingBefore(level: Int) -> CGFloat {
        switch level {
        case 1: return heading1SpacingBefore
        case 2: return heading2SpacingBefore
        default: return heading3SpacingBefore
        }
    }

    /// Line height shared by TextKit 2 and SwiftUI so both surfaces draw each line at the
    /// same height and baseline position.
    static func lineMetrics(for font: UIFont, multiple: CGFloat?) -> BlockLineMetrics {
        guard let multiple else { return .natural }
        let target = max(font.lineHeight, (font.pointSize * multiple).rounded())
        let extra = max(0, target - font.lineHeight)
        return BlockLineMetrics(lineHeight: target, lineSpacing: extra)
    }

    /// Outer vertical gap between two adjacent blocks on both the reading and editing surfaces.
    static func interBlockSpacing(from previous: BlockKind, to current: BlockKind) -> CGFloat {
        if case .heading(let level) = current {
            return headingSpacingBefore(level: level)
        }
        if case .heading = previous {
            return headingSpacingAfter
        }
        if blockHasAdornment(previous) && blockHasAdornment(current) {
            return listItemSpacing
        }
        return blockSpacing
    }

    /// The gap between a list adornment (bullet, number, checkbox) and its text.
    static let adornmentSpacing = DocsSpacing.spaceXS

    /// The checklist checkbox glyph. One size for both surfaces, and larger than
    /// either used to be (reading 20pt, editing 17pt) — it is the document's one
    /// touchable adornment. It still scales with Dynamic Type, because
    /// `MaterialSymbol` scales by default.
    static let checkboxSize: CGFloat = 24

    /// Horizontal padding for the checkbox target, returned to the layout so
    /// the glyph does not move. Vertical growth is bounded separately by the
    /// inter-row gap, preventing adjacent checklist targets from overlapping.
    ///
    /// **Not** `(rowMinHeight - checkboxSize) / 2`. That arithmetic looks right
    /// and lands at 43pt: a `MaterialSymbol` is a `Text`, so what it occupies is
    /// its glyph's typographic box (23pt for a 24pt symbol), not its point size.
    /// The derived value was also untestable — substituting the definition into
    /// `checkboxSize + 2 * padding == rowMinHeight` gives an identity that holds
    /// for any pair of values. A token with headroom is both correct and
    /// checkable.
    static let checkboxHitPadding = DocsSpacing.spaceSM

    static let checkboxVerticalHitPadding = listItemSpacing / 2

    /// The quote's leading accent bar.
    static let quoteBarWidth: CGFloat = 4

    /// Inner padding for the two decorated blocks (quote, verbatim panel).
    static let decorationPadding = DocsSpacing.spaceSM

    /// A quote's text is padded less vertically than a code panel's — it is
    /// prose in an aside, not a block of source.
    static let quoteVerticalPadding = DocsSpacing.spaceXS

    static let decorationRadius = DocsRadius.md

    /// A divider's breathing room above and below.
    static let dividerVerticalPadding = DocsSpacing.spaceXS

    /// How far each nesting level of a list item is inset from the one above.
    /// Roughly an adornment plus its gap, so a child's bullet sits under its
    /// parent's text, the way a nested list reads on the web.
    static let listIndentStep = DocsSpacing.spaceMD

    /// The leading inset for a block nested `indent` levels deep — a list item,
    /// or an image, attachment or link line nested under one. Both surfaces
    /// apply it to every such row, always — zero at the top level — so a row's
    /// structure never changes when it is indented or outdented, and a leaf
    /// sits exactly where a list item at its depth would.
    static func listIndentInset(_ indent: Int) -> CGFloat {
        CGFloat(max(0, indent)) * listIndentStep
    }
}

// MARK: - Decoration

/// The chrome a block draws *around* its text.
///
/// Applied through one `ViewModifier` (`editorBlockDecoration(_:)`) so the
/// reading `Text` and the editing `UITextView` cannot be decorated differently.
enum EditorBlockDecoration: Equatable {
    case none
    /// A brand-coloured leading bar over a sunken panel.
    case quote
    /// A sunken panel for text that is shown verbatim (code, and `.unknown`
    /// markdown that is not plain prose).
    case verbatimPanel
}

/// True when a block's text is shown **verbatim in a panel** rather than as
/// prose.
///
/// `.unknown` is the only kind whose answer depends on its *text*: a paragraph
/// that merely spilled across lines is prose (`unknownRendersAsProse`), while a
/// table or an HTML fragment is not. That is why every function here takes the
/// text as well as the kind — the reading surface has always made this
/// distinction, and the editing surface used to ignore it and put *every*
/// `.unknown` block in a monospaced panel.
func blockRendersVerbatim(_ kind: BlockKind, text: String) -> Bool {
    switch kind {
    case .codeBlock:
        return true
    case .unknown:
        return !unknownRendersAsProse(text)
    case .heading, .paragraph, .bulletItem, .numberedItem, .checklistItem, .quote, .divider, .image, .attachment:
        return false
    }
}

func blockDecoration(for kind: BlockKind, text: String) -> EditorBlockDecoration {
    if case .quote = kind { return .quote }
    return blockRendersVerbatim(kind, text: text) ? .verbatimPanel : .none
}

// MARK: - Text appearance

/// Line height metrics derived from a scaled font and rhythm multiple.
struct BlockLineMetrics: Equatable {
    /// Target line height in points, or `nil` to keep the font's natural line height.
    let lineHeight: CGFloat?
    /// Extra space beyond `font.lineHeight` (`0` when natural). TextKit 2 puts it above the
    /// glyphs of every line; a centring `.baselineOffset` would shrink the drawn line by itself.
    let lineSpacing: CGFloat

    static let natural = BlockLineMetrics(lineHeight: nil, lineSpacing: 0)
}

/// The typography and colour a block's text is drawn with, as raw tokens.
///
/// Raw `TypographySpec`/hex rather than `Font`/`Color`/`UIFont`: this stays a
/// pure `Equatable` value the parity tests can compare directly, and each
/// surface converts it at render time — the same split the design-system style
/// resolvers use.
struct BlockTextAppearance: Equatable {
    let spec: TypographySpec
    let design: Font.Design?
    let isItalic: Bool
    /// A completed to-do. Drawn on **both** surfaces: the strikethrough used to
    /// exist only while reading, so tapping into a checklist un-struck every
    /// finished item at once.
    let isStruckThrough: Bool
    let colorLightHex: UInt32
    let colorDarkHex: UInt32
    /// Target line-height multiple, or `nil` to keep the font's natural line height (code).
    let lineHeightMultiple: CGFloat?
}

func blockTextAppearance(for kind: BlockKind, text: String, theme: AppTheme = .white) -> BlockTextAppearance {
    let light = DocsPalette(theme: theme, isDark: false)
    let dark = DocsPalette(theme: theme, isDark: true)
    switch kind {
    case .heading(let level):
        return BlockTextAppearance(
            spec: headingSpec(level: level), design: nil, isItalic: false, isStruckThrough: false,
            colorLightHex: light.textPrimary, colorDarkHex: dark.textPrimary,
            lineHeightMultiple: EditorBlockMetrics.headingLineHeightMultiple)

    case .quote:
        return BlockTextAppearance(
            spec: DocsTypographySpec.body, design: nil, isItalic: true, isStruckThrough: false,
            colorLightHex: light.textSecondary, colorDarkHex: dark.textSecondary,
            lineHeightMultiple: EditorBlockMetrics.bodyLineHeightMultiple)

    case .checklistItem(let checked):
        return BlockTextAppearance(
            spec: DocsTypographySpec.body, design: nil, isItalic: false, isStruckThrough: checked,
            colorLightHex: light.textPrimary, colorDarkHex: dark.textPrimary,
            lineHeightMultiple: EditorBlockMetrics.bodyLineHeightMultiple)

    case .codeBlock, .unknown:
        // The `.unknown` branch is why this takes the text: a prose `.unknown`
        // is body text on both surfaces, only a verbatim one is monospaced.
        let monospaced = blockRendersVerbatim(kind, text: text)
        return BlockTextAppearance(
            spec: monospaced ? DocsTypographySpec.code : DocsTypographySpec.body,
            design: monospaced ? .monospaced : nil, isItalic: false, isStruckThrough: false,
            colorLightHex: light.textPrimary, colorDarkHex: dark.textPrimary,
            lineHeightMultiple: monospaced ? nil : EditorBlockMetrics.bodyLineHeightMultiple)

    case .paragraph, .bulletItem, .numberedItem:
        return BlockTextAppearance(
            spec: DocsTypographySpec.body, design: nil, isItalic: false, isStruckThrough: false,
            colorLightHex: light.textPrimary, colorDarkHex: dark.textPrimary,
            lineHeightMultiple: EditorBlockMetrics.bodyLineHeightMultiple)

    case .divider, .image, .attachment:
        // Leaves that host no text at all; grouped here to keep the switch exhaustive.
        return BlockTextAppearance(
            spec: DocsTypographySpec.body, design: nil, isItalic: false, isStruckThrough: false,
            colorLightHex: light.textPrimary, colorDarkHex: dark.textPrimary,
            lineHeightMultiple: nil)
    }
}

private func headingSpec(level: Int) -> TypographySpec {
    switch level {
    case 1: return DocsTypographySpec.title1
    case 2: return DocsTypographySpec.title2
    default: return DocsTypographySpec.headline
    }
}

extension BlockTextAppearance {
    /// The SwiftUI font the reading surface draws with, at the given text size.
    func font(dynamicTypeSize: DynamicTypeSize) -> Font {
        DocsDocumentFont.font(spec, design: design, italic: isItalic, dynamicTypeSize: dynamicTypeSize)
    }

    var color: Color {
        Color(lightHex: colorLightHex, darkHex: colorDarkHex)
    }

    /// The UIKit font the editing surface draws with.
    ///
    /// Built at the token's reference size and then scaled through
    /// `UIFontMetrics`, so the editor tracks Dynamic Type like the SwiftUI
    /// labels around it. Scaling changes only the rendered size — never the
    /// buffer — so every `NSRange` in the editor stays the source offset it
    /// always was.
    func uiFont(dynamicTypeSize: DynamicTypeSize) -> UIFont {
        let base: UIFont
        if design == .monospaced {
            base = .monospacedSystemFont(ofSize: spec.size, weight: uiFontWeight(spec.weight))
        } else {
            base = DocsDocumentFont.face(spec, italic: isItalic)
        }
        return scaledUIFont(base, for: spec, dynamicTypeSize: dynamicTypeSize)
    }

    var uiColor: UIColor { UIColor(color) }
}

// MARK: - Decoration modifier

extension View {
    /// Draws a block's panel/quote chrome around its text.
    ///
    /// One modifier for both surfaces: the reading `Text` and the native
    /// editor's attributed string are decorated by the same code, so they
    /// cannot drift.
    func editorBlockDecoration(_ decoration: EditorBlockDecoration) -> some View {
        modifier(EditorBlockDecorationModifier(decoration: decoration))
    }
}

/// The chrome is expressed as **value-varying modifiers on one structural
/// shape**, never as a branch that swaps the decorated view.
///
/// That is load-bearing on the editing surface: converting the focused block's
/// kind (a "> " shortcut, a slash command, a toolbar tap) must not recreate the
/// `UITextView`, or the keyboard drops mid-conversion. Only the *overlay's*
/// content is conditional, and the text view is a sibling of it — its identity
/// in the modifier chain is unchanged.
private struct EditorBlockDecorationModifier: ViewModifier {
    @Environment(\.docsTheme) private var theme
    let decoration: EditorBlockDecoration

    func body(content: Content) -> some View {
        content
            .padding(.vertical, verticalPadding)
            .padding(.leading, leadingPadding)
            .padding(.trailing, trailingPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background)
            // The bar is overlaid *before* the clip, so the panel's rounded
            // corners cut it exactly as they did when the reading surface drew
            // the bar as a sibling inside its clipped `HStack`. Clipping first
            // and overlaying after leaves a square-cornered bar sitting proud of
            // a rounded panel.
            .overlay(alignment: .leading) {
                if decoration == .quote {
                    RoundedRectangle(cornerRadius: DocsRadius.xs)
                        .fill(theme.colors.brandFill)
                        .frame(width: EditorBlockMetrics.quoteBarWidth)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    private var verticalPadding: CGFloat {
        switch decoration {
        case .none: return 0
        case .quote: return EditorBlockMetrics.quoteVerticalPadding
        case .verbatimPanel: return EditorBlockMetrics.decorationPadding
        }
    }

    /// A quote's text clears its own accent bar; a panel's does not have one.
    private var leadingPadding: CGFloat {
        switch decoration {
        case .none: return 0
        case .quote: return EditorBlockMetrics.quoteBarWidth + EditorBlockMetrics.decorationPadding
        case .verbatimPanel: return EditorBlockMetrics.decorationPadding
        }
    }

    private var trailingPadding: CGFloat {
        decoration == .none ? 0 : EditorBlockMetrics.decorationPadding
    }

    private var background: Color {
        decoration == .none ? .clear : theme.colors.surfaceSunken
    }

    private var cornerRadius: CGFloat {
        decoration == .none ? 0 : EditorBlockMetrics.decorationRadius
    }
}

// MARK: - Adornment

/// Checkboxes sit beside the first line's capital-height center, rather than
/// sharing the top of two fonts with different ascenders and leading.
extension VerticalAlignment {
    private enum ChecklistFirstLine: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
    }

    static let checklistFirstLine = VerticalAlignment(ChecklistFirstLine.self)
}

func blockRowAlignment(_ kind: BlockKind) -> VerticalAlignment {
    switch kind {
    case .checklistItem: return .checklistFirstLine
    case .bulletItem, .numberedItem: return .firstTextBaseline
    default: return .top
    }
}

enum EditorChecklistAlignment {
    /// SwiftUI's system text-style font includes its optical-size metrics;
    /// UIKit's custom scaled editor font has its own metrics. Use each actual
    /// font's cap height, keeping the checkbox's common ink center unchanged.
    static func reading(in dimensions: ViewDimensions, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        let font = DocsDocumentFont.uiFont(
            DocsTypographySpec.body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: uiContentSizeCategory(for: dynamicTypeSize))
        )
        return dimensions[.firstTextBaseline] - font.capHeight / 2
    }

    static func editing(in dimensions: ViewDimensions, font: UIFont) -> CGFloat {
        dimensions[.top] + font.ascender - font.capHeight / 2
    }
}

/// The Material glyph's actual ink center above its baseline. A symbol font's
/// cap height describes letters, not this Private-Use-Area checkbox.
private func checkboxCenterAboveBaseline(checked: Bool, size: CGFloat) -> CGFloat {
    let font = MaterialSymbolFont.uiFont(size: size, fill: false) as CTFont
    var character = UniChar((checked ? MaterialIcon.check_box : .check_box_outline_blank).codepoint)
    var glyph: CGGlyph = 0
    CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
    return CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, nil, 1).midY
}

/// A list block's leading adornment — bullet, number, or checkbox.
///
/// Shared by both surfaces so the text column starts at the same x on each. The
/// checkbox is a real control where `onToggleChecklist` is supplied, including
/// both production surfaces. Reading has a separate text tap to enter editing.
/// Callers without a toggle callback get a plain glyph.
struct EditorBlockAdornment: View {
    @Environment(\.docsTheme) private var theme
    let kind: BlockKind
    let numberedIndex: Int
    /// Non-nil makes the checkbox a button. The bullet and the number are never
    /// interactive on either surface.
    var onToggleChecklist: (() -> Void)?

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var checkboxSize = EditorBlockMetrics.checkboxSize

    /// How many times *this person* has tapped the checkbox. The selection haptic triggers on
    /// this and not on `checked`, so it fires for a tick or untick they made and never for the
    /// first render or for a collaborator's edit arriving over sync (which flips `checked`
    /// without a tap). Haptics are not motion, so Reduce Motion does not gate it.
    @State private var userTickCount = 0
    /// The glyph's swell while a tick lands; only ever true when Reduce Motion is off.
    @State private var isPulsing = false

    var body: some View {
        switch kind {
        case .bulletItem:
            Text("•")
                .documentFont(DocsTypographySpec.body)
                .foregroundStyle(theme.colors.textPrimary)

        case .numberedItem:
            Text("\(numberedIndex).")
                .documentFont(DocsTypographySpec.body)
                .monospacedDigit()
                .foregroundStyle(theme.colors.textPrimary)

        case .checklistItem(let checked):
            if let onToggleChecklist {
                Button {
                    userTickCount += 1
                    pulse()
                    onToggleChecklist()
                } label: {
                    checkbox(checked: checked)
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.selection, trigger: userTickCount)
                .accessibilityLabel(
                    checked ? loc[.editor_checklist_not_done_a11y] : loc[.editor_checklist_done_a11y])
            } else {
                checkbox(checked: checked)
            }

        default:
            EmptyView()
        }
    }

    /// A short swell on the glyph: up fast, back with a small overshoot. Drawn with
    /// `scaleEffect`, which moves nothing in layout, and skipped under Reduce Motion.
    private func pulse() {
        guard DocsMotion.checklistPulses(reduceMotion: reduceMotion) else { return }
        withAnimation(DocsMotion.checklistPulseRise) {
            isPulsing = true
        } completion: {
            withAnimation(DocsMotion.checklistPulseSettle) { isPulsing = false }
        }
    }

    /// Grow the hit rect, then give the growth back to the layout.
    ///
    /// A plain `.frame(44)` would work for the target, but this is the adornment
    /// of a first-line-aligned row, so the taller box would move the glyph below
    /// the first line of the text it is meant to sit beside. The pair leaves the
    /// glyph exactly where it is and grows the target — and, because the two
    /// paddings cancel, callers without a toggle callback occupy the same space
    /// as either surface's button.
    ///
    /// Vertical padding consumes half the inter-row gap on each side. The
    /// targets meet without overlapping, so tapping near a row boundary cannot
    /// arm its neighbour. The target's height is the row pitch; enforcing 44pt
    /// would need a taller row shared with the reading surface.
    private func checkbox(checked: Bool) -> some View {
        let glyphCenter = checkboxCenterAboveBaseline(checked: checked, size: checkboxSize)
        return MaterialSymbol(checked ? .check_box : .check_box_outline_blank, size: EditorBlockMetrics.checkboxSize)
            .foregroundStyle(checked ? theme.colors.brandFill : theme.colors.textTertiary)
            .scaleEffect(isPulsing ? DocsMotion.checklistPulseScale : 1)
            .alignmentGuide(.checklistFirstLine) {
                $0[.firstTextBaseline] - glyphCenter
            }
            .padding(.horizontal, EditorBlockMetrics.checkboxHitPadding)
            .padding(.vertical, EditorBlockMetrics.checkboxVerticalHitPadding)
            .contentShape(Rectangle())
            .padding(.horizontal, -EditorBlockMetrics.checkboxHitPadding)
            .padding(.vertical, -EditorBlockMetrics.checkboxVerticalHitPadding)
            // The glyph's line box is taller than a text line: it overflows, so the text alone sets
            // the row's height, as in the native editor. The alignment guide survives the frame.
            .frame(height: checkboxSize / 2)
    }
}

/// True when the kind draws a leading adornment, i.e. when the row needs the
/// `adornmentSpacing` gap at all.
func blockHasAdornment(_ kind: BlockKind) -> Bool {
    switch kind {
    case .bulletItem, .numberedItem, .checklistItem:
        return true
    case .heading, .paragraph, .quote, .codeBlock, .divider, .image, .attachment, .unknown:
        return false
    }
}

extension View {
    /// Centres this editor content in the Mac's reading column: `DocsSpacing.readingColumnWidth` of
    /// text plus the editor's gutter each side. Full width on iPhone and iPad.
    func readingColumn() -> some View {
        frame(maxWidth: DocsPlatform.isMac ? DocsSpacing.readingColumnWidth + 2 * EditorBlockMetrics.gutter : .infinity)
            .frame(maxWidth: .infinity)
    }
}
