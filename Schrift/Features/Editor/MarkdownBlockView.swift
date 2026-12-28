import SwiftUI

/// Parse inline markdown for display, preserving whitespace (so multi-line
/// prose keeps its line breaks) and autolinking bare URLs.
///
/// `AttributedString(markdown:)` renders explicit `[text](url)` links, and the
/// system parser may also autolink a bare URL (`https://…`) itself. We run a link
/// data detector over the rendered characters afterwards and attach a link
/// only where one isn't already present, so bare URLs become tappable without
/// double-linking the target of an existing link.
///
/// A markdown link to another document on `serverHost` is marked with
/// `DocumentLinkChipAttribute` *before* our autolinking — so only an explicit
/// `[Title](url)` becomes a page chip, as on the editing surface — and is left
/// un-underlined. A link run whose text is its own URL is treated as a bare URL
/// the parser autolinked, never a chip (`markDocumentLinks`). The default `""`
/// marks nothing.
///
/// The reading surface builds every row on every redraw, so results are memoized in a
/// bounded `NSCache`. The output is a pure function of `(text, theme, serverHost, spec,
/// isItalic, dynamicTypeSize, legibilityWeight)` — the theme tints links (dynamic light/dark
/// pair), the host decides which links are chips, and the rest set the size and weight of
/// inline-code runs and, with Bold Text on, bold ones — so that is the whole key.
func markdownInlineText(
    _ text: String, theme: AppTheme = .white, serverHost: String = "",
    spec: TypographySpec = DocsTypographySpec.body, isItalic: Bool = false,
    dynamicTypeSize: DynamicTypeSize = .large, legibilityWeight: LegibilityWeight? = nil
) -> AttributedString {
    let sizeKey = uiContentSizeCategory(for: dynamicTypeSize).rawValue
    let weightKey = uiLegibilityWeight(for: legibilityWeight).rawValue
    let specKey = "\(spec.size)\u{0}\(spec.weight)\u{0}\(spec.textStyle)\u{0}\(isItalic)"
    let key =
        "\(theme.rawValue)\u{0}\(serverHost)\u{0}\(sizeKey)\u{0}\(weightKey)\u{0}\(specKey)\u{0}\(text)" as NSString
    if let cached = inlineTextCache.object(forKey: key) { return cached.value }
    var attributed =
        (try? AttributedString(markdown: text, options: inlineMarkdownOptions)) ?? AttributedString(text)
    markDocumentLinks(in: &attributed, serverHost: serverHost)
    autolinkBareURLs(in: &attributed)
    removeUnopenableLinks(in: &attributed)
    styleLinks(in: &attributed, theme: theme)
    styleInlineFonts(
        in: &attributed, spec: spec, isItalic: isItalic, dynamicTypeSize: dynamicTypeSize,
        legibilityWeight: legibilityWeight)
    inlineTextCache.setObject(InlineTextCacheEntry(attributed), forKey: key)
    return attributed
}

/// Ranges collected before any is written, for the reason `styleLinks` gives.
private func markDocumentLinks(in attributed: inout AttributedString, serverHost: String) {
    guard !serverHost.isEmpty else { return }
    let ranges = attributed.runs.filter { run in
        guard let link = run.link else { return false }
        // Newer Foundation parsers autolink bare URLs themselves, so a link run is not
        // proof of `[label](url)`. A run whose visible text *is* its URL is a bare URL.
        let label = String(attributed[run.range].characters)
        let target = link.absoluteString
        if label == target || label + "/" == target || label == target + "/" { return false }
        return isDocumentLink(link, serverHost: serverHost)
    }.map(\.range)
    for range in ranges {
        attributed[range][DocumentLinkChipAttribute.self] = true
    }
}

/// `NSCache` stores class instances only; this carries the value struct.
private final class InlineTextCacheEntry {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

/// `NSCache` is documented thread-safe; `nonisolated(unsafe)` only lifts Swift 6's
/// `Sendable` requirement on the global.
nonisolated(unsafe) private let inlineTextCache: NSCache<NSString, InlineTextCacheEntry> = {
    let cache = NSCache<NSString, InlineTextCacheEntry>()
    cache.countLimit = 512
    return cache
}()

/// One link detector for every render. `NSDataDetector` matching is thread-safe and the
/// instance is never mutated, so sharing it is safe.
private let linkDetector = try? NSDataDetector(
    types: NSTextCheckingResult.CheckingType.link.rawValue)

private let inlineMarkdownOptions = AttributedString.MarkdownParsingOptions(
    interpretedSyntax: .inlineOnlyPreservingWhitespace)

private func autolinkBareURLs(in attributed: inout AttributedString) {
    let plain = String(attributed.characters)
    guard !plain.isEmpty, let detector = linkDetector else { return }

    let fullRange = NSRange(plain.startIndex..<plain.endIndex, in: plain)
    for match in detector.matches(in: plain, options: [], range: fullRange) {
        guard let url = match.url, let stringRange = Range(match.range, in: plain) else { continue }
        let lower = plain.distance(from: plain.startIndex, to: stringRange.lowerBound)
        let upper = plain.distance(from: plain.startIndex, to: stringRange.upperBound)
        let attributedRange =
            attributed.index(
                attributed.startIndex, offsetByCharacters: lower)..<attributed.index(
                attributed.startIndex, offsetByCharacters: upper)
        // Skip spans that markdown already turned into a link.
        guard !attributed[attributedRange].runs.contains(where: { $0.link != nil }) else { continue }
        attributed[attributedRange].link = url
    }
}

/// A link the editing surface would not open (`isOpenableLink`) is plain text here too.
/// Ranges collected before any is written, for the reason `styleLinks` gives.
private func removeUnopenableLinks(in attributed: inout AttributedString) {
    let ranges = attributed.runs.filter { run in
        run.link.map { !isOpenableLink($0.absoluteString) } ?? false
    }.map(\.range)
    for range in ranges {
        attributed[range].link = nil
    }
}

/// Paints every link run — markdown's and the autolinker's alike — the way the
/// **editing** surface paints one: `textBrand`, single-underlined.
///
/// Without this, a `[label](url)` run fell through to SwiftUI's default link
/// styling, which is the environment tint and carries no underline — so a
/// document's links changed colour *and* gained an underline the instant the
/// user tapped into edit mode. Applied after `autolinkBareURLs` so a bare URL
/// is styled by the same rule rather than by a second, nearly-identical one.
///
/// Note what this does **not** buy: the editing surface has no bare-URL
/// autolinker at all (that would mean teaching `InlineMarkdown` — the scanner
/// the full-overwrite save re-parses — a construct it does not model), so a
/// bare `https://…` is still brand-coloured *and underlined* while reading and
/// plain while editing — this runs after the autolinker, so it paints those runs
/// too. Neither difference moves a glyph, and closing it is not worth touching
/// that scanner.
///
/// The ranges are collected **before** anything is written. Setting an attribute
/// splits and merges runs, so mutating inside `for run in attributed.runs` would
/// be rewriting the collection being walked — and `AttributedString.Index` is
/// only guaranteed valid against the value it was taken from. Two links in one
/// paragraph is all it takes to reach that. (Same reason `autolinkBareURLs`
/// above collects its matches from a plain `String` snapshot first.)
///
/// A page chip (`DocumentLinkChipAttribute`) takes the brand ink but no
/// underline — its background and page glyph mark it as a link instead,
/// matching the editing surface's document-link style.
private func styleLinks(in attributed: inout AttributedString, theme: AppTheme) {
    let linkRanges = attributed.runs.filter { $0.link != nil }.map { run in
        (range: run.range, isChip: run.attributes[DocumentLinkChipAttribute.self] == true)
    }
    for link in linkRanges {
        attributed[link.range].foregroundColor = theme.colors.textBrand
        if !link.isChip {
            attributed[link.range].underlineStyle = .single
        }
    }
}

/// Explicitly sets the monospaced document font on every `.code` run, at the surrounding
/// block's size and weight. SwiftUI's `.code` presentation intent only switches to a
/// monospaced face on a system-font base; with a `Font(UIFont)` Charter base it would
/// otherwise draw in Charter — and a fixed code token would draw a heading's inline code at
/// body size. Bold and italic come from the run's own intents, so a bold code run stays bold.
/// With Bold Text on, the whole line is already bold, so bold runs get the next heavier face.
private func styleInlineFonts(
    in attributed: inout AttributedString, spec: TypographySpec, isItalic: Bool,
    dynamicTypeSize: DynamicTypeSize, legibilityWeight: LegibilityWeight?
) {
    let styledRuns = attributed.runs.compactMap {
        run -> (range: Range<AttributedString.Index>, isCode: Bool, bold: Bool, italic: Bool)? in
        guard let intent = run.inlinePresentationIntent else { return nil }
        let isCode = intent.contains(.code)
        let bold = intent.contains(.stronglyEmphasized)
        let italic = isItalic || intent.contains(.emphasized)
        guard isCode || (legibilityWeight == .bold && bold) else { return nil }
        return (run.range, isCode, bold, italic)
    }
    for run in styledRuns {
        attributed[run.range].swiftUI.font = DocsDocumentFont.font(
            spec, design: run.isCode ? .monospaced : nil, italic: run.italic, bold: run.bold,
            dynamicTypeSize: dynamicTypeSize, legibilityWeight: legibilityWeight)
    }
}

/// True when an `.unknown` block is plain prose that spilled across lines (e.g.
/// a paragraph with a hard line break) and should render as rich inline text
/// rather than verbatim monospace. Tables (`|`), HTML (`<`), standalone images
/// (`![`), and indented continuation content stay verbatim so structure and
/// content are never reinterpreted. (The reading surface draws a clean GFM table
/// as a grid instead — `parseMarkdownTable` — but this answer still decides the
/// editing surface's panel for it.)
func unknownRendersAsProse(_ text: String) -> Bool {
    let lines = text.components(separatedBy: "\n")
    guard lines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
    return lines.allSatisfy { line in
        if line.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        guard let first = line.first, first != " ", first != "\t" else { return false }
        return !line.hasPrefix("|") && !line.hasPrefix("![") && !line.hasPrefix("<")
    }
}

/// The reading surface's half of the editor.
///
/// Everything that decides how a block's **text** is drawn — its font, colour,
/// strikethrough, decoration and the spacing of the row around it — comes from
/// `EditorBlockStyle`, the same table the native editor's
/// `AttributedDocumentProjection` reads, so a block draws identically whether
/// the user is reading it or editing it. Do not decide any of that from a
/// `DocsFont`/`DocsSpacing` token reached for here: that is exactly how the two
/// surfaces drifted apart.
///
/// The leaf arms below (divider, image, attachment, and the fallbacks for a url
/// that is not this server's) do name tokens directly. That is not an exception
/// being smuggled in: `AttributedDocumentProjection` names the *same* tokens in
/// its own leaf arms, so there is one value in two places rather than two
/// values.
///
/// That catches a token that changes what a leaf row *occupies* — a font, a
/// padding — and nothing else. A **colour** is invisible to a height
/// measurement, so `theme.colors.borderDefault` on the divider (the only token that
/// arm names directly) and `theme.colors.textPrimary` on the two text fallbacks are
/// held by inspection alone. Said plainly because the previous version of this
/// sentence claimed a drifting token "fails rather than ships", which a height
/// comparison cannot deliver.
///
/// The `.unknown` arm's table grid (`MarkdownTableView`) is the one reading-only
/// exception: it names `DocsFont`/`DocsSpacing` itself and has no editing twin,
/// because editing a table edits its markdown in the verbatim panel. `docs/standards/editor-save.md`
/// records that its height differs between the two surfaces.
struct MarkdownBlockView: View {
    @Environment(\.docsTheme) private var theme
    let block: EditorBlock
    /// Origin the embedded image gate compares against (`imageLoadPolicy`), and
    /// the one an attachment link must be on to render as a card at all.
    /// Required (no default) so a new render site can't silently skip the gate.
    let serverOrigin: String
    var numberedIndex: Int = 1
    /// Chrome only: it changes what an *uncached* attachment card says, never
    /// whether a cached one opens.
    var isOffline: Bool = false
    var onToggleChecklist: (() -> Void)? = nil
    var onTapText: (() -> Void)? = nil

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight

    var body: some View {
        switch block.kind {
        case .divider:
            // Labelled, like the editing surface's divider: a rule the eye reads
            // as structure was silent to VoiceOver on this surface alone.
            Rectangle()
                .fill(theme.colors.borderDefault)
                .frame(height: 1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, EditorBlockMetrics.dividerVerticalPadding)
                .accessibilityLabel(loc[.editor_divider_a11y])

        case .image(let alt, let url):
            // Inset like a list item at the same depth — always, zero when flat —
            // so a photo nested under an item reads as its child.
            Group {
                if let imageURL = URL(string: url) {
                    MarkdownImageView(alt: alt, url: imageURL, serverOrigin: serverOrigin, isOffline: isOffline)
                } else {
                    Text("![\(alt)](\(url))")
                        .documentFont(DocsTypographySpec.code, design: .monospaced)
                        .foregroundStyle(theme.colors.textPrimary)
                }
            }
            .padding(.leading, EditorBlockMetrics.listIndentInset(block.indent))

        case .attachment(let name, let url):
            // Classification happens in the parser now, so this arm just draws
            // what it is given. An `AttachmentDisplay` is still rebuilt through
            // `parseAttachmentLink` rather than from the block's associated
            // values, because the card needs the validated document/file ids and
            // extension — and because a block whose url no longer matches this
            // server (a document opened after switching servers) must fall back
            // to plain link text rather than render a card it cannot load.
            Group {
                if let display = parseAttachmentLink("[\(name)](\(url))", serverOrigin: serverOrigin) {
                    AttachmentCardView(display: display, isOffline: isOffline)
                } else {
                    Text(
                        markdownInlineText(
                            "[\(name)](\(url))", theme: theme, dynamicTypeSize: dynamicTypeSize,
                            legibilityWeight: legibilityWeight)
                    )
                    .documentFont(DocsTypographySpec.body)
                    .foregroundStyle(theme.colors.textPrimary)
                }
            }
            .padding(.leading, EditorBlockMetrics.listIndentInset(block.indent))

        case .unknown:
            // A GFM table is drawn as a grid while reading. The block stays `.unknown`
            // — its source is saved back verbatim and edited as markdown — so this is
            // display only; anything that is not cleanly a table keeps the panel.
            if let table = parseMarkdownTable(block.text) {
                MarkdownTableView(table: table, serverOrigin: serverOrigin)
                    .padding(.leading, EditorBlockMetrics.listIndentInset(block.indent))
            } else {
                textRow
            }

        default:
            textRow
        }
    }

    /// Every kind that carries text, drawn through the shared adornment slot,
    /// appearance table and decoration — the structural twin of the native
    /// editor's editable row.
    private var textRow: some View {
        HStack(
            alignment: blockRowAlignment(block.kind),
            spacing: blockHasAdornment(block.kind) ? EditorBlockMetrics.adornmentSpacing : 0
        ) {
            EditorBlockAdornment(
                kind: block.kind, numberedIndex: numberedIndex,
                onToggleChecklist: onToggleChecklist)
            if let onTapText {
                blockText
                    .editorBlockDecoration(blockDecoration(for: block.kind, text: block.text))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTapText)
            } else {
                blockText
                    .editorBlockDecoration(blockDecoration(for: block.kind, text: block.text))
            }
        }
        .padding(.leading, EditorBlockMetrics.listIndentInset(block.indent))
        // The last line's leading, which SwiftUI leaves out and TextKit 2 puts below the panel.
        .padding(.bottom, leading)
    }

    private var leading: CGFloat {
        let appearance = blockTextAppearance(for: block.kind, text: block.text, theme: theme)
        return EditorBlockMetrics.leading(
            for: appearance.uiFont(dynamicTypeSize: dynamicTypeSize, legibilityWeight: legibilityWeight),
            multiple: appearance.lineHeightMultiple)
    }

    @ViewBuilder private var blockText: some View {
        let textSize = dynamicTypeSize
        let appearance = blockTextAppearance(for: block.kind, text: block.text, theme: theme)
        // A verbatim block's text is literal — running it through the markdown
        // parser would promise formatting its own panel says is not applied.
        let isVerbatim = blockRendersVerbatim(block.kind, text: block.text)
        let content =
            isVerbatim
            ? AttributedString(block.text)
            : markdownInlineText(
                block.text, theme: theme, serverHost: documentLinkHost(forOrigin: serverOrigin),
                spec: appearance.spec, isItalic: appearance.isItalic, dynamicTypeSize: textSize,
                legibilityWeight: legibilityWeight)
        let segments = isVerbatim ? [] : inlineTextSegments(content)
        let chips = segments.contains(where: \.isDocumentLink) ? chipRendering(appearance: appearance) : nil
        let text =
            (chips.map { chip in
                documentLinkChipText(segments, icon: chip.icon, band: chip.band, iconColor: theme.colors.textBrand)
            } ?? Text(content))
            .font(appearance.font(dynamicTypeSize: textSize, legibilityWeight: legibilityWeight))
            .lineSpacing(leading)
            .foregroundStyle(appearance.color)
            .strikethrough(appearance.isStruckThrough)
            .modifier(DocumentLinkChipRendering(renderer: chips?.renderer))
            .alignmentGuide(.checklistFirstLine) { dimensions in
                EditorChecklistAlignment.reading(
                    in: dimensions, dynamicTypeSize: textSize, legibilityWeight: legibilityWeight)
            }

        // Branched rather than handing every kind an empty value: VoiceOver
        // skips an empty one, so it misbehaves either way, but stating an
        // accessibility attribute on eleven kinds in order to state it for one
        // reads as though they all have a value to give.
        if let checklistStateDescription {
            text.accessibilityValue(checklistStateDescription)
        } else {
            text
        }
    }

    /// What a block with page chips draws them with: the metrics, icon band and
    /// icon the editing surface computes from the same `UIFont`
    /// (`appearance.uiFont`, the editing row's font), so the icon slot is the
    /// same whole-point width on both surfaces and a line wraps at the same word.
    private func chipRendering(
        appearance: BlockTextAppearance
    ) -> (icon: Image, band: DocumentLinkChipIconBand, renderer: DocumentLinkChipRenderer)? {
        let font = appearance.uiFont(dynamicTypeSize: dynamicTypeSize, legibilityWeight: legibilityWeight)
        let metrics = DocumentLinkChipMetrics(fontSize: font.pointSize)
        let band = DocumentLinkChipIconBand(font: font)
        let image = DocumentLinkChipIconCache.image(metrics: metrics, band: band)
        guard let cgImage = image.cgImage else { return nil }
        // Decorative: the title beside it is what VoiceOver reads (as a link).
        let icon = Image(decorative: cgImage, scale: image.scale).renderingMode(.template)
        return (icon, band, DocumentLinkChipRenderer(fill: theme.colors.brandFillSubtle, metrics: metrics))
    }

    /// A completed to-do's state, spoken.
    ///
    /// The eye reads it from the checkbox glyph and the strikethrough, and
    /// VoiceOver gets neither: `MaterialSymbol` is `accessibilityHidden` (its
    /// glyph is a Private-Use-Area character with no spoken text) and a
    /// strikethrough is not announced — so a checklist read aloud gave no clue
    /// which items were done. A *state*, not the editing checkbox's action label
    /// ("Mark as done"): nothing here toggles it, the row's tap enters the
    /// editor.
    ///
    /// Set on the `Text` itself rather than by collapsing the row with
    /// `.accessibilityElement(children: .combine)`. Combining would be the
    /// conventional way to give a row a value, but it flattens the element tree,
    /// and this `Text` can hold inline links that VoiceOver reaches through the
    /// Links rotor. Whether combining really would drop them is not something
    /// this repo can assert — it runs no VoiceOver tests — and between two
    /// options that both add the announcement, the one that cannot take anything
    /// away is the right bet.
    private var checklistStateDescription: String? {
        guard case .checklistItem(let checked) = block.kind else { return nil }
        return checked ? loc[.editor_checklist_state_done_a11y] : loc[.editor_checklist_state_not_done_a11y]
    }
}

private struct MarkdownBlockCatalog: View {
    @Environment(\.docsTheme) private var theme
    private var sampleBlocks: [EditorBlock] {
        [
            EditorBlock(kind: .heading(level: 1), text: "Reading rhythm"),
            EditorBlock(kind: .paragraph, text: "Visit https://docs.llun.dev for details."),
            EditorBlock(kind: .paragraph, text: "A [markdown link](https://example.com) inline."),
            EditorBlock(kind: .heading(level: 2), text: "Linked pages and lists"),
            // Links to other documents on this server: page chips, inline
            // and alone on their line. The external link above keeps its
            // underline.
            EditorBlock(
                kind: .paragraph,
                text: "See [Roadmap](\(serverOrigin)/docs/\(previewDocumentID)/) for the plan."),
            EditorBlock(
                kind: .bulletItem, text: "[Meeting **notes**](\(serverOrigin)/docs/\(previewDocumentID)/)"),
            EditorBlock(kind: .bulletItem, text: "Second item sits closer to the first."),
            EditorBlock(kind: .quote, text: "A quote should read as its own aside."),
            EditorBlock(kind: .unknown, text: "Line one with https://a.example\nLine two continues."),
            // Same-origin attachment: auto-loads.
            EditorBlock(kind: .image(alt: "diagram", url: "https://docs.llun.dev/media/sample.png")),
            // Off-origin image: tap-to-load placeholder.
            EditorBlock(kind: .image(alt: "tracker", url: "https://tracker.example/beacon.png")),
            // Same-origin uploaded attachment: renders as a card, not a link.
            EditorBlock(kind: .paragraph, text: "[Q3 report.pdf](\(attachmentURL))"),
            // The same card with nothing cached and no network.
            EditorBlock(kind: .paragraph, text: "[Notes.docx](\(attachmentURL))"),
            // Off-origin link of the same shape: stays ordinary prose.
            EditorBlock(
                kind: .paragraph,
                text: "[elsewhere.pdf](https://files.example/media/\(previewDocumentID)/attachments/x.pdf)"),
        ]
    }

    var body: some View {
        let blocks = sampleBlocks
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                    let topSpacing: CGFloat =
                        index == 0
                        ? 0
                        : EditorBlockMetrics.interBlockSpacing(from: blocks[index - 1].kind, to: block.kind)
                    MarkdownBlockView(
                        block: block,
                        serverOrigin: serverOrigin,
                        isOffline: block.text.contains("Notes.docx")
                    )
                    .padding(.top, topSpacing)
                }
            }
            .padding()
        }
    }

    private let serverOrigin = "https://docs.llun.dev"
    private let previewDocumentID = "11111111-1111-4111-8111-111111111111"
    private var attachmentURL: String {
        "\(serverOrigin)/media/\(previewDocumentID)/attachments/22222222-2222-4222-8222-222222222222.pdf"
    }
}

/// The card reads `AttachmentLoader` from the environment, so every preview that
/// can render one must inject it — transitively, for any parent that embeds this
/// view (see the environment-store rule in `docs/standards/localization-and-appearance.md`).
///
/// The **cache** is pre-seeded rather than the loader's state table, because
/// `loadIfNeeded` re-checks the disk even for an already-`.cached` entry (it has
/// to: eviction can delete a file out from under a live card). Seeding a state
/// alone would fall straight through to a real network request from the canvas.
/// A seeded file shows the state worth reviewing — a ready attachment — and asks
/// for nothing. The downloading/failed/offline states are pinned by
/// `attachmentCardState`'s tests.
@MainActor private func previewAttachmentLoader() -> AttachmentLoader {
    let origin = "https://docs.llun.dev"
    let ready =
        "\(origin)/media/11111111-1111-4111-8111-111111111111/attachments/"
        + "22222222-2222-4222-8222-222222222222.pdf"
    let cache = AttachmentCacheStore(
        directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("SchriftPreviewAttachments", isDirectory: true))
    if let display = parseAttachmentLink("[preview](\(ready))", serverOrigin: origin) {
        _ = cache.store(Data("%PDF-1.4\n%preview\n".utf8), for: display, ifGeneration: cache.generation)
    }
    return AttachmentLoader(
        client: DocsAPIClient(baseURL: URL(string: "\(origin)/api/v1.0/")!),
        serverOrigin: origin,
        cache: cache)
}

#Preview("Light") {
    MarkdownBlockCatalog()
        .environment(LocalizationStore())
        .environment(previewAttachmentLoader())
        .environment(ImageLoader.inert())
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    MarkdownBlockCatalog()
        .environment(LocalizationStore())
        .environment(previewAttachmentLoader())
        .environment(ImageLoader.inert())
        .preferredColorScheme(.dark)
}
