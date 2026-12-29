# Editor & the on-device save (`Yjs/` in SchriftCore)

- **Hide completed is a reading presentation preference, off by default and remembered
  per document on this device.** `NativeTextSurface.setChecklistPresentation(hidesCompleted:settlingIDs:)`
  hides checked items and everything nested under them presentation-only — no Yjs
  write, no model change — recomputed after a non-text patch or fold change.
  Options holds the switch (`OptionsAction.Kind.hideCompleted`, offered only while a page with a
  checklist is read); `ChecklistReadingControls` is the header line with the hidden count and "Show
  completed", drawn only while something is hidden; it stays reachable when every item is, and an
  all-hidden list is not an empty document. A tick made while hiding stays on screen, checked, for a
  short beat (`ChecklistSettlingStore`, 300 ms, 150 ms under Reduce Motion) and only then
  hides inside the collapse animation — never tick and hide in one transaction, or
  the row animates out still drawn unticked. Editing always exposes every block.
  The choice is applied before the document's first frame (`HideCompletedStore`, see
  [persistence](persistence.md)), and editing never changes it.
  Preserve `EditorBlockAdornment`'s first-line alignment and dense hit-target rules.
  Verify production reading scrolling and reveal at default/accessibility sizes,
  beyond pure projection tests.
- **List items and media leaves nest through `EditorBlock.indent`, never a tree.**
  The Markdown model's `blocks` stay flat; a block is a child of the nearest earlier list
  item one level shallower. Two kinds nest: bullet/numbered/checklist items, and
  **leaves** (`blockNestsAsLeaf`: an image, an attachment, or a paragraph that is
  nothing but one `[label](url)` link — the origin-less spelling of an attachment,
  which must nest exactly as the attachment does). `normalizedListIndents` is the
  invariant: each nesting block is clamped to `nestingBase` of the block above
  (one level under a list item, level with a nested leaf — a leaf never has
  children — zero after anything else), at most `maxListIndent`; everything else is
  zero. A document with no nested leaves normalizes exactly as before. The parser
  and serializer apply it, so no caller has to reason about the items around it.
  The native editor's indent/outdent is the document engine's own command (see
  `docs/standards/document-engine.md`); the flat model only normalizes. The reading
  surface insets a row — leaf rows included, and the queued-photo card — by
  `EditorBlockMetrics.listIndentInset(indent)` **unconditionally** (zero at the top).
  `numberedIndex` counts per level, skipping deeper items and deeper nested
  leaves (a photo under item 1 does not restart item 2). Nesting has **no
  incremental spelling** (`BlockNoteWrite` can *insert* a nested subtree — the Docs 6
  save opts in with `allowsNestedInserts: true`; the default refuses one —
  but diffs only a flat list; the projection reads a
  nested `blockGroup` as opaque), so the markdown-diff save path treats a nested
  document as a whole.
  **A nested link line that stops being a link is zeroed in place** by
  normalization: typing past the link, cutting it with Return, merging prose into
  it, an inline marker, removing the link, or converting it to a heading ends the
  list there and flattens every nested sibling after it — a photo under the same
  item. A line that keeps it a link line keeps its level.
- **The server's markdown export flattens nested leaves; a JSON read overlay
  restores them.** BlockNote 0.51.4's `blocksToMarkdownLossy` prints a photo
  or file nested under a list item as a column-zero line after a blank one — and
  restarts the list it interrupted at the top level (`* a` with children
  `[image, * b]` exports as `* a`, the image, `* b`, all flat; the items after the
  break keep their depth *relative to the first one*, so `T{img, Sub{SubSub}}`
  exports `* Sub` flat and `  * SubSub` one level under it). So the markdown from
  `formatted-content/` carries a nested leaf **flat**, and the parser keeps that
  shape flat. The nested spelling the parser reads (`parseNestedLeaf`) is the app's
  own, written by `serializeMarkdown`: tight, at the parent's content column, no
  blank line (`- [ ] Task\n  ![photo.png](url)\n  [report.pdf](url)\n- [ ] Next\n`).
  **The editor's content reads put the nesting back** from the document's BlockNote
  tree (`DocsAPIClient.formattedContentTree` → `formatted-content/?content_format=json`,
  whose `content` is the block array with `children`): `EditorViewModel
  .recoveringLeafNesting` runs between the content fetch and the cache/baseline
  update in the native reader's deferred offline-cache refresh and in the native
  conflict-resolution fetch, so the cache, baseline and every comparison see one
  body. It asks only when
  `markdownMayHideLeafNesting` (a leaf directly after a list item — the only shape the
  flattening produces) and the read is still permitted, and every failure — transport,
  decode, a tree whose `updated_at` differs from the markdown's, a tree that does not
  fit — installs the flat export exactly as before; it never throws. The overlay
  (`leafNestingOverlay`, `LeafNestingOverlay.swift`) is pure and answers **three
  ways**: `.recovered(markdown:)` (the tree restores nesting), `.confirmedFlat` (the
  tree was read, matches, and nests nothing but the list items the export already
  shows) and `.unknown` (everything else — every failure above included). It is
  **all-or-nothing**: list items (by kind), images and attachments are *anchors*,
  both sides list theirs in document order (the tree pre-order, with depth), and the
  sequences must match exactly; every anchor must sit under list items only in the
  tree; each anchored block takes its tree depth (list items the export pulled up
  included), `normalizedListIndents` must keep every one of them, and the result must
  read back as the markdown under the export's flattening and round-trip through the
  parser — else `.unknown`, and the flat body is installed. A tree that nests
  something the export cannot show and the overlay cannot restore (a paragraph or a
  preview `pdf` under an item) is `.unknown`, never `.confirmedFlat`. Media nodes that export nothing
  (a docs `pdf` with the default `showPreview`, a url-less placeholder) are not
  anchors; a `video` anchors as an image (it exports image syntax); a link-only
  paragraph and an off-origin file are not anchors, so a tree `file` whose url is not
  this server's declines the whole overlay. The tree decode is minimal, defensive and
  **depth-capped** (`BlockNoteTreeNode.maxNestingDepth`, 64 → `.decoding`), the
  `Lib0Decoder` lesson. Because a body cached flat compares equal to its restored
  revalidation, a clean read installs a fetch that *adds* leaf nesting
  (`fetchedMarkdownRevealsLeafNesting`) even though the body otherwise matches. That
  check compares against **`serializeMarkdown(blocks)`**: a basis-keyed check
  short-circuited on every later fetch — the nesting was never shown and the next
  save un-nested it on the server. Keyed on the blocks, the first read installs it
  (and it reveals `serverCopy`, so a follow-up read whose tree fails still carries
  it). The reverse needs **positive evidence**: only
  `.confirmedFlat` installs a flat body over a screen that nests a leaf (a co-author
  un-nested it on the web). An
  `.unknown` flat read is *not* evidence — it is what a transient failure, a server
  without the JSON format and a stale pairing all produce — so it never un-nests the
  screen, and `serverCopyKeepingLeafNesting` keeps the nested spelling of the same
  content in the cache and the baseline too (`cacheServerCopy` and the cached copy
  "Keep the server version" installs through); without that, one failed tree read rewrote
  the cached nesting flat and the next (offline) open showed it flat. Because the two spellings differ, `canonicalMarkdown` is
  **leaf-nesting insensitive**: it runs both sides through `flattenedLikeServerExport`,
  the model of exactly what the export does (verified against
  `@blocknote/server-util` on every shape in `LeafNestingOverlayTests`; zeroing leaf
  indents and renormalizing instead re-attaches a *second* sibling after the leaf,
  which the export does not), so a draft holding nested leaves never reads as
  diverged from the server's flat export of the body it pushed — no false conflicts,
  no "server changed" churn. The cost is that a change that only nests or un-nests a
  leaf is invisible to those comparisons, which is why only the tree's verdict moves
  it. A first open with no cached copy and an `.unknown` read still shows the flat
  export, exactly as before the overlay.
- **The reading surface draws every block through `BlockTextAppearance`.** The
  reading surface is SwiftUI `Text` (`MarkdownBlockView`); the native editor draws
  its own text. Never reach for a `DocsFont`/`DocsSpacing`/`DocsColor` token
  directly to decide how a block's *text* is drawn, or how the row around it is
  spaced — that goes through
  `EditorBlockStyle.swift` in `Schrift/Features/Editor/`. (The leaf arms — divider,
  image, attachment, and the two "this url is not ours" text fallbacks — do name
  tokens directly, and that is fine: a token in a leaf is a shared constant; a
  token deciding a text row's font is a second copy of the table. If you add a
  leaf kind, add it there.)
  - `EditorBlockMetrics` — gutter (`DocsSpacing.gutter`, the app-wide page inset
    the editor's own error banner already used), inter-block gap, adornment gap,
    checkbox size + hit padding, quote/panel padding, divider padding, header
    spacings.
  - `blockTextAppearance(for:text:)` → raw tokens, converted to `Font`/`Color`
    by the reading surface. It takes the **text**, not just the kind, because
    `.unknown` is the one kind whose appearance depends on it — a paragraph that
    merely spilled across lines is body prose, and only a table/HTML fragment is
    verbatim monospace in a panel.
  - `editorBlockDecoration(_:)` — the quote bar and the verbatim panel.
  - `EditorBlockAdornment` — bullet, number, checkbox. The checkbox is a
    `Button` where a toggle closure is supplied. The symmetric positive/negative
    padding pairs grow the target and give every point back, so callers without a
    toggle callback occupy identical space. It is 24pt — the document's one
    touchable adornment. Horizontal growth uses `checkboxHitPadding`; vertical
    growth uses `checkboxVerticalHitPadding`, up to half the row gap, so targets fit
    the row pitch without overlap. Check real taps near adjacent-row boundaries,
    not just the dimensions of an isolated padded glyph. The normal scheme includes
    `SchriftChecklistUITests/ChecklistHitTests` for those actual row-edge taps.
    Checklist rows use `checklistFirstLine`, centering the Material glyph's
    actual font bounds on the first text line's capital-height center. These
    metrics live in `EditorBlockStyle` and scale with Dynamic Type. Do not
    substitute top alignment or a fixed 44pt box: equal row heights do not prove
    first-line alignment.
  - `EditorDocumentHeader` — the title plus the reach/status/presence row. An
    untitled document shows an "Untitled" placeholder. **A new page is created with no
    title at all** (`createDocument(title: "")`, and the same empty title through
    `createChild(documentID:title:)` for a subpage), and the editor is handed the raw title, so
    the placeholder stays a placeholder: an English "Untitled document" written at create
    time — or passed in where the title is nil — is stored on the server and shown in every
    language. Lists render a blank title through `documentTitle(_:)`.
- **The save status lives in the shared header's status slot, not in a strip
  above the canvas.** `saveStatusDisplay`'s precedence is untouched — a recorded
  conflict still refuses to claim a sync or to offer a retry that would only
  re-park — and `.none` falls through to the reading sync caption instead of
  collapsing, so the slot is never empty. The Mac title bar shows the same
  status (`macTitleBarStatus`), with "Edited just now" for `.save`. The status **scrolls with the
  document** rather than staying pinned, and nothing becomes unreachable: the
  toolbar keeps **Done**, which flushes the native session. The one exception is a
  **failed** save on iPhone and iPad, which is pinned above the page instead (below).
- **Presence is drawn once, in the shared header.** `presentedPeerCount` stays as
  the freshness rule (peer state is only as fresh as the last socket message, so
  offline suppresses it) and gates the header's bar. Don't re-add a second
  presence affordance.
- **The scroll anchor degrades, it never corrupts.** A remote change can re-mint
  the id of a block whose content changed, so an anchor naming an edited block can
  go stale; an unresolvable id simply scrolls nowhere and the surface opens where
  it is. `.header` and `.trailer` are stable across that, and the reading
  surface's own `.refreshable` is only reachable from the top, where the anchor is
  `.header`. Worth knowing before "fixing" a report of the editor opening at the
  top after a co-author's edit.
- **A table is drawn as a grid while reading.** A GFM
  table stays one `.unknown` block (its source is saved back verbatim); only
  `MarkdownBlockView` reinterprets it, via `parseMarkdownTable` and
  `MarkdownTableView` (`MarkdownTable.swift`), when the block's text is cleanly a
  table — anything else keeps the verbatim panel.
  Columns share the width like a web table's and scroll sideways once they
  can't each keep `MarkdownTableColumnWidths.minimumColumnWidth`.
- **The reading surface autolinks bare URLs.** `NSDataDetector` makes a bare
  `https://…` brand-coloured. Closing the gap with the native editor would mean
  teaching `InlineMarkdown` — the scanner the full-overwrite save re-parses — a
  construct it does not model, which is not worth a colour difference on one run
  with no reflow — `styleLinks` paints every link run, autolinked ones included,
  so the bare URL differs by an underline as well as a colour, and neither moves
  a glyph. Explicit `[label](url)` links *do* match: `markdownInlineText` paints
  them `textBrand` + single-underlined — except
  a link to another document on this server, which is a page chip (next bullet). A bare *document* URL is never a chip: a link run
  whose visible text is its own URL is never chip-marked (the system parser may
  autolink it before we do), so only an explicit link can add the chip's icon width.
- **A document link is a "page chip" while reading, and it is display only.**
  `Features/Editor/DocumentLinkChip.swift`: rounded `brandFillSubtle` background,
  `textBrand` ink, **no underline**, a `description` (page) glyph before the title;
  external links keep the underline. Which links qualify is `isDocumentLink`, the
  exact rule `documentLinkAction` opens in-app (`DocumentLink.swift` — one rule,
  not two); the host comes from the required `serverOrigin` via
  `documentLinkHost(forOrigin:)`. The markdown never changes. The reading surface
  splits `markdownInlineText`'s output (`DocumentLinkChipAttribute`) into
  `inlineTextSegments`, composes icon image + word joiner + title by
  interpolation, and a `TextRenderer` (`DocumentLinkChipRenderer`, applied only
  to blocks with a chip) fills the backgrounds. Accepted residuals:
  the icon is not itself tappable (the title is); the trailing padding
  overlaps the next character rather than reserving width; two
  *adjacent* links to the same document merge into one chip; a
  link glued to the preceding letter (`x[Page](…)`) may break before the icon;
  and an explicit link whose label is its own
  URL (`[https://…/docs/<id>/](same url)`) is not a chip, because it
  cannot be told apart from a bare URL the parser autolinked.

The backend stores content as an opaque base64 **Yjs CRDT** blob and has **no
markdown write endpoint**. Understand this before touching the save path:

- **Read**: `GET /documents/{id}/formatted-content/?content_format=markdown`.
- **Save, pre-Docs-6** (full overwrite): editor blocks → markdown → `MarkdownYjs.encode`
  builds a **byte-exact Yjs v1 update on-device** (a hand-written lib0 encoder in
  the package's `Yjs/`) → `PATCH /documents/{id}/content/` with the base64 bytes, then
  `PATCH /documents/{id}/` for the title. **Two requests, no temporary document.**
  (This replaced an older 4-request temp-document technique that some dated plan
  docs still describe.)
- **Save, Docs 6** (incremental — the route choice is under
  [Networking](networking.md#networking-networking-in-schriftcore)): `GET` the collaboration server's
  gc'd state → `BlockNoteIncrementalSave` integrates it into a throwaway `YDoc`
  (fresh random client id, never one the document holds; always `destroy()`ed),
  projects it **without** an interlinking origin, aligns the markdown's blocks with
  it (`BlockNoteAlignment`: an LCS over identical visible content leaves those
  blocks untouched — a lossy block's unmodeled props/marks survive — then gaps are
  paired positionally only where the old block is `.modeled` and the new has no
  children; the rest is removed/inserted) → `BlockNoteWrite.applyEdit` → `PATCH
  {"update": base64}` — **skipped** when nothing was minted or deleted (emptiness
  is read off the store, independently of the transaction encoder's update size)
  — then the title PATCH. The **content written is exactly the markdown**,
  the same overwrite semantics as the classic save. **This is not a merge of
  co-author edits:** the save diffs the editor's *whole* document against the
  server's state *at save time*, so a concurrent edit survives only if it lands inside
  the GET→PATCH window; an edit a co-author made to a block after this user loaded the
  document is **reverted** by the save unless the draft/conflict rules
  (`draftSyncDecision`, keyed on `updated_at`) catch it first. Those rules depend on
  Docs 6 bumping the document's `updated_at` when the collaboration server stores
  content, which upstream's UPGRADE.md says happens only when the collaboration server
  is configured with **`YHUB_JWT_PRIVATE_KEY`** — without it `updated_at` stops
  following editor edits, so that is a deployment requirement. Only blocks the
  alignment can anchor are left untouched — unchanged non-opaque blocks, plus
  `unknownNode:*` and document-link blocks — **plus every server block the markdown
  cannot spell that the user left alone** (`BlockNotePreservation`): before alignment,
  each non-`.modeled` server block gets a rule for recognising its markdown *shadow* in
  the same gap (a modeled node: the same node, runs and expressible props; anything
  else: the same words in order across a run of blocks — a table's pipe lines, a
  callout's emoji paragraph, a toggle and its flattened children; a media node: one
  block naming its URL), the shadow is replaced by an exact copy of the server block,
  and the pair is forced into the alignment so `BlockNoteWrite` writes nothing for it.
  Nodes the export never spells (`invisibleNodes`: a PDF preview, page break, math,
  diagram, columns) are kept where they were when no shadow is found. The web's columns are a
  `columnList` **directly in the `blockGroup`** (no `blockContainer`), carrying its own `id`;
  `YBlockProjection` projects it opaque as `unknownNode:columnList` with that id — projected
  id-less, it tripped the empty-id refusal below and **every** save of a page with columns
  failed as `.decoding` with no HTTP failure to show (seen on TestFlight 0.103–0.106). The `.text`
  words skip inline `math` (the export drops it without a trace) — except that a math block the
  editor models as one block (a paragraph, heading, quote or childless list item, matched by `.text`)
  gets no rule when another non-invisible top-level block shares its math-free words, so it is rebuilt
  from the markdown and loses its formula (main's behaviour before inline math was kept) rather than
  taking its look-alike's place; `.invisible` blocks keep their rule and are never counted, a
  `.listTree` is already tied to its base block, and a multi-block shadow (a table) is kept — and `.exact` compares the
  replica's runs coalesced like the parser's (an underlined word mid-sentence is scrubbed into
  its own run), or an untouched paragraph holding either was rebuilt and lost it. Anything the
  user edited no longer matches and is written from the markdown as before. A **nested
  list item** gets `Rule.listTree`: kept only when one *untouched* new block has the same
  text (each node's exact runs — punctuation, marks, link targets, but not the trailing blanks the
  list parsers strip or a split only an unknown mark made; only the words when the
  replica's inline content does not read as runs, such as a mention, and then only when no
  other item or base block reads alike), the same tree of nodes (`treeShape`) **and**, node
  for node, the same expressible props as the server item, because the editor models its structure and a re-indent or a
  nested tick keeps every word yet must be written — and only where `untouched` maps that
  block to the base block the server item was (`placingListTrees`, an LCS of the server
  blocks with the base), so two look-alike siblings cannot swap on a delete or reorder. Rebuilding untouched
  ones on every save (the old behaviour) deleted the subtree a co-author was typing in:
  keystrokes landing between the GET and the PATCH were lost, and two rebuilds of one item
  from the same state left both copies (TestFlight 0.103.0,
  `testAnUntouchedNestedListItemIsLeftInPlaceForACoAuthorTypingInIt`). Still rebuilt
  from the markdown: one the user edited (re-indented, ticked, re-worded, moved); every
  one when the save has no recorded base; one whose text, tree or expressible props a
  co-author changed on the server since the base; and one whose subtree holds no text, which
  has no words to match — a rebuilt one's nested media then resets web-set props the markdown does not carry
  (an image's `caption`, `previewWidth`, `textAlignment`; a file's `caption`). **Docs 6's
  `updated_at` is not a content clock** (yhub's compaction bumps it ~10 s after edits,
  best effort; any Django PATCH, the app's own title PATCH included, bumps it at once),
  so `draftSyncDecision` rule 2 can miss a co-author's fresh edit — a known gap that needs
  a content version for the baseline, not a quick fix. Refused as
  `.decoding` (nothing PATCHed): undecodable state, pending structs, a non-canonical
  root, a non-countable `blockGroup` child, or empty/duplicate block ids — the differ
  maps old blocks to live containers by position and id. The web's document-link
  node projects opaque without an origin so it is never text-reconciled (its one
  item sits where the link text has several characters); a second projection
  **with** the origin supplies its runs so an untouched one is still anchored and
  kept as a node instead of being flattened to a plain link. Known, accepted: an
  opaque/lossy block the user *changed* is rewritten from markdown (same as the
  classic save), and a web `file` node is anchored only via its `unknownNode:` reason
  (props and runs were fully read). `saveDocumentContent`'s half-land contract is
  unchanged: throws ⇒ body unconfirmed; non-nil ⇒ body landed, title failed.
- The encoder's output **must stay byte-identical** to what the real Yjs library
  produces; it is locked by golden hex tests (`YjsEncoderTests`). Do not "clean
  up" the byte layout. Marks and block props are **ordered tuple arrays** (order
  changes the emitted bytes) — never dictionaries. Advance the Yjs clock by
  `.utf16.count` but serialize bytes as `.utf8`. Build any JSON that embeds user
  data (e.g. a link URL) with `JSONSerialization`, never string interpolation.
- **Parse markdown conservatively** so a full-overwrite save never destroys
  content: anything the editor can't model is preserved verbatim as `.unknown`
  blocks; ambiguous inline spans stay literal. The one indented line that
  classifies is a **nested list item**: a list line directly under a list item (no
  blank line, spaces only — a tab stays verbatim), at or past that item's content
  column and less than four columns past it, and no deeper than `maxListIndent`.
  `serializeMarkdown` writes it back at the parent's content column (two spaces
  under `- `, three under `1. `), which is also what the server's export emits, and
  `canonicalizeLine` strips that indentation so the round-trip gate compares the
  item itself. On save it becomes a BlockNote child in a nested `blockGroup`
  (`BlockNoteBlock.children`, golden-pinned by
  `testNestedListChildrenGoInANestedBlockGroup`) — a **saved-bytes change**, signed
  off, that replaced writing nested lines back as literal-text paragraphs. Known,
  accepted: the parser measures against the *source* marker width and the
  serializer renumbers, so a child under a wider source marker than it gets back
  (`100. a` then a 4-space `- b`) reads verbatim first and nests after one save — no
  content is lost either way.
  The other indented line that classifies is a **nested leaf** (`parseNestedLeaf`):
  an image line, or a line that is nothing but one `[label](url)` link, indented
  **exactly** to an open list item's content column (no band — the app's serializer
  is its only writer), directly under the list (no blank line), spaces only, no
  deeper than `maxListIndent`. It is read conservatively: only when the run of
  nested leaves it starts is followed by something that cannot be a lazy
  continuation of it (end of document, a blank line, a column-zero fence, divider
  or classified line, or a nested list item) — otherwise the whole run takes the
  verbatim path, so a leaf is never classified while a sibling after it is not.
  `serializeMarkdown` writes a nested leaf tight at its parent's content column; a
  non-list block after one gets a blank line (or it would read back as a lazy
  continuation), and `canonicalizeLine` strips an indented leaf-shaped line's
  indentation on both sides of the round-trip gate. The queued-photo rewriter and
  remover (`markdownRewritingPendingAttachment`/`markdownRemovingPendingAttachment`) ask the
  parser which lines are this record's image blocks (`pendingAttachmentImageLines`,
  over `parseEditorBlocksTracingLines`), so they touch a nested queued photo — or a
  nested photo would be held by the save hold but never rewritable, a permanent
  wedge — and **only** an indented line the parser nests: an indented placeholder
  anywhere else (indented code, under prose, a wrong column, after a blank line) is
  verbatim text the hold never counted, and is left byte-for-byte alone.
  **Saved bytes of server-authored content do not move.** The server's export never
  writes an image or link line at a list item's content column directly under the
  item — it prints a nested leaf at column zero after a blank line (verified against
  `@blocknote/server-util` 0.51.4 on the shapes in `LeafNestingOverlayTests`) — so
  only the app's own nested spelling classifies as a nested leaf, and every document
  the server authored parses, and re-saves, exactly as it did before.
- A standalone `![alt](url)` line with an **absolute http(s) URL** is a
  first-class `BlockKind.image(alt:url:)` block (classified in the parser's
  `parseClassifiedLine` chain via `parseImageLine`, so classification and
  `canonicalizeLine` stay consistent). `alt`/`url` are raw `String`s — **never**
  round-trip the url through `URL`; the backend's `extract_attachments()` matches
  it byte-for-byte. It maps to a real BlockNote `image` **leaf** node (the markdown
  alt becomes `name`, since BlockNote renders the `<img>` alt from `name`). The
  encoder supports leaf blocks that carry props: `hasTextChild` excludes `divider`
  **and** `image`, and props are emitted for every block. The image byte layout is
  locked by a golden fixture (`YjsEncoderTests.testImageBlockIsLeafWithProps`)
  captured from `@blocknote/core@0.51.4` (the version the docs frontend pins) —
  the image block has **no `textColor`**, and `previewWidth` is emitted as
  `undefined` (`YAnyValue.undefined` → lib0 `writeAny` 127), not omitted. In the
  editor an image renders as a **non-editable leaf** (like a divider): it deletes
  as a unit, is never converted, and never receives inline markers. Photos are
  inserted through that same block. The native editor's slash menu and media
  inspector insert an empty `.image` block first (as the web does) and hand the
  bytes to `NativeMediaUploads`, which queues them at once — online or offline —
  and lets the coordinator upload and commit the block's props through a headless
  lease of the document's replica, so the upload lands whether the editor is
  still open or not. A block deleted, retyped or filled meanwhile refuses the
  commit and drops the record; the URL written is always the server's own media
  URL for this document. A local document (no server id) is refused with a
  notice. `PhotosPicker` is the out-of-process system picker — **no**
  photo-library usage description and **no** `project.yml` change (never pass
  `photoLibrary:`, which makes it in-process and *would* need one).
  `preparedImageData` rebuilds the upload from a bare `CGImage`, passing no source
  properties (only the JPEG quality), so the original photo's EXIF — **including GPS
  coordinates** — is dropped: never copy the source properties into
  `CGImageDestinationAddImage` (locked by
  `ImagePreparationTests.testStripsGPSAndIdentifyingMetadata`). A see-through
  image is written as PNG instead, keeping its alpha (JPEG past 8 MB), and
  `preparedVideoData` copies only a video's own video and audio samples into a new movie with no
  metadata (the export sharing filter alone keeps the device make and model, and a track whose
  samples live in another file is refused; containers iOS cannot rewrite, such as WebM, go as
  picked; a 3G2 is written as a 3GP, the container iOS can write)
  (`VideoPreparationTests`). Anything
  ambiguous stays `.unknown` and renders **verbatim**: a relative url, an
  indented line, trailing text, a `]` in the alt, or a url with whitespace or
  unbalanced parens. The last one is load-bearing — `URL(string:)` accepts `(`
  and `)`, and the classifier splits on the line's *last* `)` while CommonMark
  ends the destination at the first *unbalanced* one, so `![a](u)(y)` would
  otherwise save a mangled url and drop the tail. Note the column-zero contract
  means an **indented** image now renders verbatim rather than as an image (it
  used to render as one); no content is lost either way. The one exception is an
  image line at exactly an open list item's content column, which is a nested leaf
  (see the parser bullet above).
- **An embedded image is fetched on render only when it is an uploaded file on the
  user's server (`/media/…`); otherwise it is tap-to-load, without cookies.** `![alt](url)` is author-controlled
  (a co-author, a web client, a live peer), so silently fetching an
  off-origin image would disclose the *reader's* IP/User-Agent/timing to a host the
  author chose (cookies are domain-scoped, so it is the request itself that leaks,
  not the session), and any other address on the user's own server is an API or page
  route the author must not be able to call with the reader's session. `imageLoadPolicy(for:serverOrigin:)`
  (`Editor/ImageLoadPolicy.swift` in the package) decides: it composes `siteOrigin` on a
  **throwaway `URL(string:)`** on both sides (never re-normalizing
  `BlockKind.image.url`, so `extract_attachments()` byte-matching and the golden
  encoder are untouched) and fail-closes to `.confirm` on anything it can't parse or
  an empty server origin, and on a `/media/` path with an escape, a path parameter or a dot segment. It is a true origin test (scheme+host+port, host-not-suffix,
  IPv6, case-insensitive) and deliberately **stricter** than `documentLinkAction`,
  which ignores the port — a request is at stake here, not just tap interception.
  `serverOrigin` is derived once in `RootView` (`siteOrigin(for: serverURL)`) and
  threaded, required (non-defaulted), to the reading `MarkdownImageView` and to
  the native editor's image previews — so a new image render path is a compile
  error until it passes the gate; route any such path through `MarkdownImageView`
  or, in the native editor, through `ImageLoader` with the same policy.
  `ImageLoader` owns requests across the reading/editing handoff,
  joins duplicates, and checks persistent disk even offline. Consent is
  memory-only and keyed by exact URL plus session namespace; it survives the
  handoff, never a changed URL or replaced session. Cached external bytes render without
  another tap because no request is issued. Retry never bypasses consent.
  `ImageTransport` delegates to `ImageDataClient`, whose ephemeral session has no ambient cookies,
  credential storage or URLCache; only an uploaded file's request receives an explicit
  cookie snapshot. Redirects stay on the initial origin, with no userinfo or
  scheme downgrade. Downloads stop at 12 MiB; shared metadata validation rejects sources over
  48 MP before decoding bounded ImageIO thumbnails. Failure/offline states remain image cards with the URL.
  `ImageCacheStore` hashes server origin, opaque session namespace and full URL,
  uses Application Support with backup exclusion, and caps entries globally at
  100 / 64 MiB (no oversized-entry exception). The namespace is persisted by
  `SessionStore` across launches and rotated synchronously by
  `forgetSignedInIdentity`; handover removes the persisted namespace, and only
  signIn successfully saving its cookie snapshot persists the replacement. Never
  let failed confirmation or a failed Keychain write pair a new account's images
  with old restored cookies. All completions check scope before publishing or
  writing. Keep disk reads/thumbnail preparation out of view bodies: asynchronous
  loading prepares images, a 12-entry / 48 MiB NSCache reuses them, and each leaf
  retains its current URL/scope presentation. RootView clears bytes on sign-out. Never reuse SignedInUserStore as
  the namespace: it can be unknown while a new login's cookies are already live.
  Inject `ImageLoader.inert()` into previews/tests that embed either image
  surface; inert loaders issue no requests. The native editor's image previews (PR06e)
  call `ImageLoader` directly, without `MarkdownImageView`: the loader applies
  `imageLoadPolicy` and consent, and `NativeBlockControls.sessionImages` repeats
  `matchesSession` against the document's required `serverOrigin`; keep any new native image
  path behind both. Keep pending-photo branches ahead
  of remote loading and never clear their store with this re-downloadable cache.
- **A generic file attachment (PDF, docx, …) is a first-class leaf block, and
  classification is enabled by an origin.** The web's BlockNote `file` block and
  docs' custom `pdf` block both export as a standalone `[name](url)` line, so
  `parseEditorBlocks(_:serverOrigin:)` mints `BlockKind.attachment(name:url:)`
  for one `parseAttachmentLink` accepts. The origin **defaults to `""`, which
  classifies nothing**, so every caller that doesn't pass one keeps today's exact
  behavior. Three gates must all pass, and each is load-bearing: the link shape is
  unambiguous (the
  `parseImageLine` conservatism — anything doubtful stays prose, which is
  lossless); `siteOrigin(for: url) == serverOrigin`, which is **what makes
  auto-download safe with no consent flow** (an off-origin url is never an
  attachment, so no request is ever issued for one — stricter than the image
  gate, which offers tap-to-load); and the decoded path is exactly
  `/media/{doc-uuid}/attachments/{file-uuid}(-unsafe)?.{ext}` with both UUIDs
  validated, re-composed and compared against the url's own decoded path. Only
  `.paragraph` classifies: an attachment line adjacent to prose is part of a
  multi-line `.unknown` block, and a card there would misrepresent what a save
  writes back. An `-unsafe` key is routine (a `.docx` sniffs as `zip`), not a
  danger signal — only the server's `Content-Disposition` differs.
- **Classification lives in `flushPending`'s single-line branch and must stay
  there.** A `.attachment` serializes back to the identical line and is
  deliberately *not* column-zero-classified, so an origin-aware parse and an
  origin-less one produce the **same serialized markdown for every input**
  (`testAttachmentClassificationNeverChangesSerializedMarkdown`). That identity is
  the entire reason `canonicalMarkdown`, `draftSyncDecision`,
  `markdownSurvivesRoundTrip` and the save coordinator can go on parsing without
  an origin and stay correct. Move it into `parseClassifiedLine` and it breaks at
  once: an attachment line adjacent to prose splits into two blocks under one
  parse and stays one `.unknown` under the other, and the sync machinery starts
  seeing differences that aren't real. The origin reaches the **encoder** without
  passing through the coordinator at all — `MarkdownYjs.encode(markdown:serverOrigin:)`
  has one production caller, `saveDocumentContent`, which reads it off the client's
  own `baseURL`; it is not defaulted there, because a boundary that moves saved
  bytes must not be crossable by forgetting an argument.
  **The one sanctioned exception is a nested leaf** (`parseNestedLeaf`): an indented
  link line under a list item is classified outside `flushPending`, as a child
  block. It keeps the identity because **structure never depends on the origin** —
  whether the line nests at all is decided by its origin-free shape
  (`attachmentLinkShape`, gate 1 of `parseAttachmentLink` factored out) — and the
  origin decides only the child's kind: `.attachment` with one, a `.paragraph`
  carrying the same link without. Both are `blockNestsAsLeaf`, nest identically and
  serialize to the same line; the identity corpus covers nested cases, and
  `testNestingUnderAListItemNeverDependsOnTheOrigin` pins the structure half.
- **`.attachment` encodes as BlockNote's `file` node — never `pdf`, for any
  type.** Four props (`backgroundColor`, `name`, `url`, `caption`); no
  `textAlignment`, no `textColor`, no `showPreview`, no `previewWidth` — a
  *different and shorter* set than the image block's, so read the golden fixture
  rather than copying the image's prop list. The `pdf` node is refused because its
  `showPreview` defaults to true and such a block exports to nothing (see below),
  which would make it invisible here and let the next full-overwrite save destroy
  it. Landing this **changed saved bytes** for documents holding a standalone
  attachment link and required sign-off, exactly as the `_`-emphasis change did;
  all pre-existing goldens are unmoved because they parse origin-less.
- **`.attachment` is a leaf like `.image`**: deletes as a unit, is never
  converted, never receives inline markers, `rendersInlineMarkdown` false, no
  text view. Both surfaces render the same `AttachmentCardView`, and both fall
  back to plain link text when the url no longer matches this server (a document
  opened after switching servers) rather than drawing a card that could never
  load.
- **Inserting an attachment mirrors the photo path exactly.** The native
  editor's slash menu and media inspector insert an empty file block and hand the
  picked bytes to `NativeMediaUploads` (`.file`), which queues them at once —
  online or offline — and lets the coordinator upload and commit the block's
  props through a headless lease of the document's replica. `.fileImporter` is
  out of process; no usage description, no `project.yml` change.
  `sanitizedAttachmentFileName` enforces the union of two unrelated requirements,
  because the picked name is interpolated into both: multipart-header safety (no
  quote, CR, LF) *and* markdown-label safety (no brackets or parens, or the
  block's own `[name](url)` line stops parsing back as one link). Size is refused
  from the file system's answer **before** the bytes are read. Any file type is
  accepted (zip included): the server sniffs and stores it under an `-unsafe` key
  rather than refusing it. One upload per block at a time.
- **Attachment bytes go through `AttachmentLoader`, and its file names are the
  server's, never the author's.** The loader is app-scoped (built in `RootView`
  beside the collaboration manager, injected through the environment) so two
  cards showing one attachment de-duplicate a single download instead of racing
  two writers over one cache file; its state is keyed by **url string**, because
  an edit can swap the url under a card that never re-rendered. It is a sanctioned
  media fetch path alongside `ImageLoader` and must stay
  origin-pinned: `DocsAPIClient.mediaData(path:)` re-checks `isSameOriginPath`
  before issuing, exactly as `checkMedia` does. `AttachmentCacheStore` names each
  file `{document-uuid}_{file-uuid}[-unsafe].{ext}` from the classifier's
  validated parts — the display label is the one author-controlled string here and
  must never reach the filesystem, and the **document** id is in the name because
  the server's access check is per document: keying on the file id alone let a
  co-author of document B name a file id cached from document C and be served C's
  bytes with *no request at all*. It evicts by **last use** with a count *and*
  byte cap, never evicting the just-written entry. Clear the store in `RootView`'s
  `onSignOut` closure alongside `DocumentContentCacheStore`.
- **Five loader rules that each closed a real defect, none of them obvious.**
  (1) **Offline withholds the network, not the disk** — `loadIfNeeded(_:
  allowsNetwork:)`. Skipping the call while offline also skips the disk read, and
  since the loader is session-scoped a cold launch in airplane mode then showed
  "Available when online" over cached bytes, defeating the feature. `isOffline`
  is chrome only *because* of this parameter, not by default. (2) **A cancelled
  download is not a failure** — tapping a block swaps the reading surface for the
  editing one and tears the card's `.task` down mid-flight; recording `.failed`
  stranded the card, since `loadIfNeeded` never auto-retries a content failure (see (5) for transport ones).
  (3) **A `.cached` state is re-validated against the disk** on both appear and
  tap — eviction can delete the file under a live card (the reading surface is not
  lazy, so an off-screen card never re-runs its `.task`), and the same call is what
  makes recency last-*use*. (4) **Markup types are cached but never previewed**
  (`attachmentIsPreviewable`): QuickLook renders HTML through WebKit, which fetches
  remote subresources, reopening the very IP/User-Agent/timing disclosure the origin
  gate closes. Key that on the **extension**, never the `-unsafe` flag, which is
  routine for `.docx`.
  (5) **A transport failure is retried once, a content failure never.** `isTransportFailure`
  (`DocsAPIError.network` or a connectivity `URLError`) marks a `.failed` as retryable: the next
  `loadIfNeeded`/`resolve` with the network allowed (the cards' `.task` ids include `isOffline`, so the flip re-runs
  them) tries once; that attempt is not re-marked, so a second failure is retry-only. `ImageLoader` does this only
  after its consent check, so retry never bypasses consent.
- **A web `pdf` block with `showPreview: true` (the web default) exports as
  nothing** — BlockNote 0.51.4's markdown serializer has no `<iframe>` handler —
  so the app never receives it and a full-overwrite save has always silently
  dropped it. Accepted, pre-existing, and **not** something to work around in the
  app: the fix is a one-line y-provider patch on the server
  (`blockSpecs/Pdf.ts` → emit the `<a>` variant it already builds for
  `showPreview: false`), after which those PDFs classify here with no app change.
  Don't add a Yjs-content read path to chase them; see `docs/architecture.md`.
- **The native route never writes a body it did not load.** `NativeEditorOpen`
  restores the document's replica (read-only when the user cannot edit) and the
  reading surface renders the cached copy; the deferred offline-cache refresh
  updates the cache and baseline only, never the on-screen replica. A save is
  enqueued from the replica the editor holds, so an empty or unloaded body is
  never pushed over the server's.
- **Only a creation action opens editing automatically.** `DocumentEditorRoute(createdDocument:)`
  carries a reference-backed `NewDocumentEntryIntent`; ordinary routes carry none. Home's
  compact push, regular-width selection, Subpages add, and Pages drawer create all use it.
  `EditorViewModel.consumeNativeNewDocumentEntryIfNeeded(canEdit:)` consumes it once so the
  native editor opens directly in Editing mode and arms the one-shot title focus request
  (`consumeNativeInitialTitleFocus`). A just-created **server** document has no loading
  screen: its body is empty by construction, so the native editor opens on an empty replica.
  This is the **one** sanctioned seed of a body not read from the server or the disk — it is
  keyed on the creation intent alone; never seed from an empty-looking fetch, a failed load or a
  default title. An ordinary open still waits for content, behind `EditorLoadingPlaceholder` (a
  page skeleton that fills the screen, so the theme's page colour reaches every edge).
  The editable shared header claims a
  separate one-time title-focus request and selects the existing title without clearing or
  dirtying it. Do not derive entry/focus from the default title, emptiness, connectivity, a
  pending-create id, or an appearance callback: refresh, reconnect, navigation restoration,
  rerenders, and local-to-server migration must never re-arm it. The title field uses a vertical
  axis so long titles wrap on both surfaces, including Dynamic Type.
- Saves go through **`DocumentSaveCoordinator`** (app-scoped; owns its `Task`s so
  navigating away never cancels a save; write-ahead draft to `PendingDraftStore`;
  per-document latest-wins coalescing; background-task assertion; draft replay). A draft
  belongs to the account that saved it: the store's plain reads, and so `storedDraft`, the
  titles and every replay, see only the signed-in account's, and none while it is unknown;
  protections read `allDraftsOfEveryAccount()`. The editor passes the sign-in it loaded under
  (`loadedSession`) to every enqueue, so its edits are filed under that account and sent only
  while it is signed in; a page is read-only while the account is unconfirmed or another
  account has unsent classic edits on it (the native route's read-only reason); `EditorScreen` replaces the view
  model when another account signs in under a mounted screen (see
  [`docs/offline-and-sync.md`](../offline-and-sync.md#drafts-belong-to-an-account)).
  View models **enqueue** on the coordinator — they never call the client to
  persist edits themselves.
- **A document created on this device has no server id, and four gates keep the
  pipeline from pretending otherwise.** `PendingDocumentCreateStore` records it
  (`PendingDocumentCreate`: `localID`, `title`, `parentID`, `createdAt`,
  `serverOrigin`, `ownerUserID`, `syncedServerID`, `replayBlockedAt`/
  `replayBlockedBuild`), the coordinator mirrors
  **every** record — protection is unconditional — and
  `isPendingCreate(documentID:)` is the predicate the holds key off. **Invariant: no *save* may ever name a pending-create id.**
  It is enforced at four gates in the coordinator, each load-bearing rather
  than defensive. (Scoped to saves deliberately: opening a local document names
  its id from places the coordinator does not own — `formattedContent`, the
  children fetch, the collaboration room, Options' delete and version history —
  and those are gated by `EditorViewModel.isLocalDocument` instead. The invariant and its enforcement now match. The create UI mints records now, so a *save* is fully guarded while
  those other paths are guarded by `EditorViewModel.isLocalDocument` instead.)
  1. **`enqueue` holds** — the same park-the-save branch the conflict hold uses.
     Without it, a keystroke PATCHes `documents/<local-uuid>/content/`, takes a
     404, and — a 404 being non-retryable — lands on `.failed`, which
     `runSyncPass` *skips*, wedging the document out of the replay meant to
     create it. Write-ahead and latest-wins still apply; only `start` is withheld.
  2. **`runSyncPass` skips it** — that pass GETs each draft's document before
     deciding, and its `.notFound`/`.forbidden` catch marks classic drafts
     `.failed` (waiting classic drafts are never deleted automatically). Skipping
     keeps local creates owned by the create replay, and the catch re-checks the
     same predicate so a local create is never marked failed as a missing server
     document.
  3. **`releaseHeldSave` refuses** — one of two paths that call `start`
     without passing through `enqueue`'s hold, reached from
     `clearResolvedConflict`, which the editor calls from five places. Releasing
     a hold on a local document would PATCH a nonexistent id straight into the
     `.failed`-then-skipped trap above. Its guard returns **before**
     `queued.removeValue`, so the held save is kept rather than dropped.
  4. **`finish`'s queued restart refuses** — the other such path: draining a
     settled save's queued slot calls `start` directly, re-applying the conflict
     hold and now the pending-create one too. Unreachable today (no save can be
     in flight for a local id), but it is the one place the invariant would
     otherwise be asserted asymmetrically, and the id migration is exactly the
     change that could make it reachable.

  `createLocalDocument(title:parentID:ownerUserID:)` mints the record **plus a
  seed draft** (so the editor's existing draft precedence renders it unchanged)
  and sets `.pendingSync` — nothing is syncing, but the work is on the device.
  **With no cached Docs 6 config there is no org to seed a replica from**, so the create affordances mint nothing (offline or under an
  unsent parent they show `create.needs_online`; a failed POST keeps its own error); `reviveAsLocalDocument` is exempt because it
  must never drop the content it carries.
  `discardPendingWork` drops the record with the draft, or a replay would resurrect
  what the user threw away. **But "a local delete is purely local" holds only while
  the record is un-checkpointed** — once `syncedServerID` is set the POST has landed
  and a real server object exists, while `isPendingCreate` is still true, so the
  local-id branch runs for exactly the case where it is false. `OptionsViewModel.delete()`
  issues the server `DELETE` there, via `syncedServerID(forLocalID:)`; without it the document survives and reappears in Home on
  the next list fetch with nothing on the device that knows about it. (`syncedServerID(forLocalID:)`
  is that accessor; `isPendingCreate` alone cannot answer it, since it stays true for a
  checkpointed record.)
  **The other direction is handled here, and must stay so**: once checkpointed,
  `pendingLocalDocuments` withholds the local row, so the **server** id is the only
  one the user is offered — and `isPendingCreate`, keyed on the local id, answers
  false for it. So `discardPendingWork` also matches a record by its
  `syncedServerID` and clears the record *and the local draft*. Without that a
  successful DELETE left both in place, the resume 404'd, the checkpoint cleared, and
  the next pass **re-POSTed the document from that draft** — a deleted document
  coming back with its old body. The 404 is indistinguishable from a co-author's
  delete, so the record has to go here, where the user's intent is still known.
  **Synthetic `Document`s (`localDocument(from:)`) must never enter a persisted
  metadata cache** — lists merge them at read time via
  `mergedWithLocalDocuments(fetched:local:)`, because a list load replaces its
  array *and* its cache entry wholesale, and a cached synthetic would afterwards
  be indistinguishable from a real document. `abilities.childrenCreate` is false and is
  read for **server** documents only — creating a sub-page under a local parent works (it
  mints a second record, which the replay sends once the parent has a server id), so the
  affordances add `isLocalDocument ||` in front of it; it stays false because a
  `POST documents/{local-uuid}/children/` is a 404. `move` and `destroy` stay false for the
  same reason: the surfaces ask `isLocalDocument` before these abilities, so flipping them
  would change no behaviour while costing the dictionary its one meaning: what the *server*
  would allow for this id, which is nothing. **That `isLocalDocument` is asked per row, not per
  screen** — `EditorViewModel.isLocalDocument(_:)` and `PagesTreeViewModel.isLocalDocument(_:)`
  answer for the sub-page being drawn. Passing a constant `false` (as the Subpages list and the
  Pages drawer both did) took Delete away from a page created here, since that row is the one
  whose dictionary denies it.
  **Protection and ownership are separate, and conflating them cost content.**
  `isPendingCreate` is deliberately **unscoped** — a record minted against another
  server still names an id that would 404 here — while one `belongsToSession`
  test (origin **and** owning user) gates both what may be **listed**
  (`pendingLocalDocuments(parentID:currentUserID:)`) and what may be **sent**
  (`isReplayable`). Scoping the holds by origin instead left a foreign record's
  draft unguarded, because `runSyncPass` walks *every* draft: signing in elsewhere
  404ed and marked it `.failed`, leaving a dormant local document looking broken instead
  of preserved. Dormant means no requests *and* no failure stamp.
  Listing and sending share one test on purpose: origin identifies the server, not
  the account, and records survive sign-out — so *showing* user B another user's
  unsynced document is the worse half of the same disclosure, since B's edits
  would land in A's document when A signs back in. An **unattributable** record
  (nil owner) is kept and protected but neither shown nor sent;
  `createLocalDocument(title:parentID:ownerUserID:)` takes a **non-optional**
  `ownerUserID` so nil can only come from a future or damaged schema, and "I don't
  know whose this is" must never resolve to "anyone may send it".
  **That makes the signed-in user id a prerequisite for the whole feature**, and it is
  only ever learned from `client.currentUser()` — so `SignedInUserStore`
  (`dev.llun.Schrift.signedInUserID`) persists it, written through from the root task and
  Profile (each dropping an answer whose `epoch` moved during the request), handed over by
  `signIn(serverURL:userID:)` from the login flows' confirming fetch, and cleared at three moments — when a login hands over its cookies
  (`noteSessionCookiesReplaced`, the moment a possibly-different account takes over), at
  sign-in, and at sign-out — plus re-asked by Home whenever it is unknown. Without it, launching offline (the entire point) yields
  no user id, local documents are not listed, and none can be minted. It is a read-through
  struct rather than a caching `@Observable`, so a reader built before the first write
  cannot answer nil forever; not in the Keychain, because it is an identifier rather than a
  credential and `…WhenUnlockedThisDeviceOnly` would hide it from a background launch.
  **The replay also refuses to run while the *drafts* store cannot decode.**
  `PendingDraftStore.loadAll` is all-or-nothing too, so one bad blob makes every
  `draft(for:)` answer nil — and `runCreatePass` would read that as "every body is empty",
  POST each record under its mint title, pass `finishMigration`'s both-drafts guard on the
  same nil, enqueue `""`, and `removePendingCreate` — turning a schema slip into destroyed
  content, which is why it asks (`holdsUnreadableData`). Not the *only* irreversible
  consumer, though: `init`'s conflict rehydration reads the same empty answer and silently
  drops every persisted hold, after which the next `enqueue` full-overwrites a server body
  the user was warned about — that one predates the replay. **The hold is now sticky**:
  `save` and `remove` quarantine unreadable bytes before reusing the live key. The first
  blob lives at `…pendingDrafts.unreadable`, further distinct blobs at
  `…pendingDrafts.unreadable.additional`; none is discarded by another document's write.
  `recoverQuarantinedDrafts` retries decoding all blobs, merges newer drafts, writes the
  live key before clearing quarantine and is idempotent. A failed recovery retains every
  blob and the hold. Recovery callers must recreate the coordinator to rehydrate recovered
  conflict stamps before replay; there is no automatic recovery UI yet.
  **Every field added to `PendingDraft`/`DraftBaseline` must still stay Optional-on-decode**;
  quarantine is recovery protection, not a reason to break existing drafts.
  **The create store's `try?` decode is all-or-nothing, so an undecodable blob means the
  records are *unknown*, not absent** — which would disarm every hold and let the
  next sync pass stamp `.failed` or a conflict onto offline-created classic documents
  (nothing is deleted either way). `holdsUnreadableData` detects it and suppresses
  `runSyncPass`'s 404/403 refusal and `.discardServerWins` conflict stamp for classic
  drafts so unknown local creates stay untouched (a native draft with `replica != nil` is
  marked `.failed` before that guard). Two details make that
  real rather than nominal — the unreadable bytes are **quarantined** to
  `…pendingCreates.unreadable` before the live key is reused (every
  read-modify-write here reads through a `loadAll` that answers empty for a corrupt
  blob and would `persist` over it), and the flag is **sticky** while a quarantine
  exists, because a clean live key next launch would re-arm those branches against the
  protected classic drafts. Every field added to the record must stay Optional-on-decode for
  the same reason.
  **The replay (`runCreatePass`) runs inside `syncPendingDrafts`'s coalesced loop,
  before `runSyncPass`, and has no triggers of its own** — sharing the funnel is
  what stops two overlapping reconnects POSTing the same record twice. It asks
  `/users/me/` once per pass (only when there is work) because `isReplayable`
  needs the account and this is the layer that can await it; a failure leaves
  everything unreplayable, which is correct rather than a reason to guess.
  **Two dependent creates are ordered by a gate plus a rewrite, never by `createdAt`**
  (2026-08-06, which is what let sub-pages of unsynced parents ship). `runCreatePass`
  skips any record whose `parentID` names a record still in `pendingCreates` — keyed on
  `isPendingCreate`, so it holds through checkpointing, because it is the *migration* and
  not the POST that repoints the child. `migrateCreatedDocument` then rewrites every record
  naming this `localID` to the server id, **immediately before `removePendingCreate`**.
  That order is the safety argument, not a preference. Each `updatePendingCreate` is its own
  whole-store write, so N sub-pages means N+1 writes and a kill can land between any two —
  what holds is that **the record's presence gates every child, whatever subset of the
  rewrites has landed**: record present ⇒ all still gated and the next pass redoes the
  migration; record gone ⇒ the loop completed, so every child names a live server id and
  `POST documents/{serverID}/children/` is valid (the checkpoint proves that document
  exists). The reverse order admits the one unsafe state — record gone, child
  still naming the dead local id, nothing gating it — in which the child POSTs
  `documents/{local-uuid}/children/`, 404s, probes, 404s again, and is **silently
  re-rooted**. Because the pass re-reads each record from the mirror, a parent and its
  sub-pages replay in one pass to any depth; `allCreates()`' oldest-first order is now only
  an optimization on top of the gate (a clock change that reverses two records costs a
  trigger, never a document). Every reason the parent is held holds its sub-pages too —
  `.failed`, replay-blocked, open editor, foreign account — and in each the child's body
  stays on disk and protected: it costs the sync, never the content.
  **`discardPendingWork` cascades through the local subtree** for the same reason the gate
  exists: an orphaned record is listed by nothing (`pendingLocalDocuments` filters on an
  no level keyed by a dead id, Home asks for `nil`) yet still holds a document body, and it is a record
  no gate holds any more, so the replay would re-root it and a deleted document would return
  to Home. `discardLocalSubtree` runs from **both** branches — keyed on the passed id when
  un-checkpointed, on `checkpointed.localID` otherwise, since a checkpointed parent is met
  and deleted under its *server* id while its sub-pages still name the local one
  (`hasPendingLocalChildren`, which the confirmation alert's extra line keys off, resolves both
  ids the same way — and **answers for the cascade, not for the relation**: a sub-page created
  offline under an ordinary *server* document is an ordinary record too, but deleting that
  document takes neither branch, so the sub-page survives and the probe later re-roots it, and
  announcing a deletion there would put a false sentence in a destructive confirmation).
  A second line covers the server's own sub-pages: when the row's `numchild` is above
  zero the alert says its subpages are deleted with it (the server's delete takes
  them), picked by the pure `deleteConfirmationMessageKey` both alert modifiers
  share — the general sentence wins when both kinds apply, and a page with nothing
  extra keeps no message at all.
  Three ordering rules: **every record in one
  store write**, the root's included (`PendingDocumentCreateStore.remove(localIDs:)` — a loop
  would leave a half-deleted subtree, i.e. the dangling-record resurrection reached through a
  kill); **records before drafts** (a draft with no record is inert and only 404s/fails if synced,
  a record with no draft POSTs an empty document); and **a sub-page whose editor is open is
  re-parented to the root rather than deleted** — every other record remover defers to an open
  editor, and this is the only one that would take a live screen's disk backing, while merely
  *skipping* it would leave it to be re-rooted by the probe later anyway. No descendant gets a
  server `DELETE` and none needs a content-cache purge: the gate held it back for exactly the
  window in which the cascade runs, so it is provably un-checkpointed. The walk is iterative
  and `visited`-guarded — it reads decoded data, where the shape is a tree only by
  construction.
  **Its ordering is the safety property**, and each step exists for a failure that
  was reasoned about: persist `syncedServerID` **first** (no idempotency key
  exists, so this write landing before anything else is the only thing between a
  process death and a duplicate — a checkpointed record resumes at migration
  instead of re-POSTing); stamp the baseline; move every id-keyed thing including
  **`queued`** (a copy of the newest keystrokes — hygiene rather than a rescue, since
  for a pending create it always agrees with the draft: `enqueue` write-ahead-saves
  from the same `save` it parks, and no save is ever in flight to make them diverge)
  (and write the draft under the
  new id *before* removing the old one — in between it is on disk twice, which is
  the point; the reverse order is what leaves a window with it nowhere); insert into the list caches so
  the document doesn't vanish from Home before the next fetch — the **recents** insert
  roots-only (a sub-page *is* appended to the children cache), and **neither cache ever
  fabricated**, since `nil` (never fetched) and `[]` (fetched, empty)
  are read as different by the lists' "is this known" logic, and Home's feed is
  fetched without a parent filter so a sub-page's place there is the server's answer
  to give; **remove the record
  last**, because it is what keeps the holds in force; then enqueue the content.
  **A replay never runs while an editor is open** on that document
  (`retainOpenEditor`/`releaseOpenEditor`), wired from `EditorView`'s `onAppear` for
  **every** document rather than only locally-created ones — the server-id guard's
  motivating case is an ordinary document opened from Home whose id a checkpointed record
  is about to migrate *onto*. **The hold is released when the view model is deallocated,
  not on `onDisappear`**: that fires on mere invisibility (a tab switch), and releasing
  there let the replay re-key a document whose screen was about to return, after which the
  editor held a dead id — a 404 teardown, and post-return keystrokes enqueued against an id
  no hold covers, then marked `.failed` on the next sweep. The cost is that any editor left pushed holds its document
  until the user pops back. Why it matters: migration re-keys everything, and
  `EditorViewModel.documentID` is a `let` captured by four sibling view models and
  by pushed `NavigationPath` values, so a live screen cannot follow the id and
  would keep writing under one the holds no longer cover. Deferring makes mid-swap
  edit loss unrepresentable. Everything that can change during the await is
  re-checked after it — **and a boolean is not enough**: a save for the *server* id that
  starts **and settles** inside the resume's fetches leaves `inFlight`/`queued` nil and
  removes its own draft, so the resume snapshots `saveMarker(documentID:)` before fetching
  and bails on `mayPredateSave`, exactly as the editor's revalidation does. Otherwise: the record is re-read from `pendingCreates` (a delete during
  the POST must not be undone — acting on the stale copy would POST a document the
  user threw away and orphan it server-side; it would *not* resurrect the record,
  which every `updatePendingCreate` on that path already guards) and `hasOpenEditor`
  is asked again.
  **A resume whose document is gone takes the body back before it drops the
  checkpoint.** A death inside the migration can leave the only copy under the
  *server* id, and the checkpoint is the last thing tying it to the record — so
  clearing first **orphans** the body: the re-POST mints a different server id and
  its body chain never looks under the old one, so it builds an **empty** document,
  and the stranded draft is left failing under a dead id once `runSyncPass` GETs it and takes the same 404.
  **And it starts over only when nothing is left under that id.** A bare `.notFound` is not
  proof the document is gone (invariant 0c), yet two effects hang off that
  premise: discharging the conflict drops the held keystrokes, and clearing `syncedServerID`
  disarms the server-id suppression — after which `runSyncPass`, next in the *same* pass on
  the *same* 404, marks the draft failed while a re-POST mints a separate document. Gating on *concurrent* activity is insufficient, because
  the user who typed under `serverID` and navigated away leaves no such witness and theirs is
  the work at stake; the sufficient question is whether anything remains to lose, so the
  start-over requires `draftStore.draft(for: serverID) == nil` — **and `!mayPredateSave(marker)`
  beside it**, because a save that started *and settled* inside the resume's fetch window has
  `finish` remove its draft, manufacturing the very emptiness the first gate reads as safe while
  the 404 may predate it (that one duplicates the document; the draft-absence gate closes the
  different harm of losing the body), plus `!hasOpenEditor(serverID)` — clearing the checkpoint
  disarms the sweep's server-id suppression, and `runCreatePass` guards only the *local* id, so
  a screen writing under `serverID` would be left unprotected — and the take-back carries the
  concurrency conjuncts for its own reason (it can run under a live editor on the server id,
  where removing the draft yanks the screen's backing and splits the conflict mirror). A
  genuinely deleted document then strands — checkpointed, unreachable, lossless — which is
  the `.forbidden` resume's accepted outcome and wants the same owed affordance. An earlier
  revision discharged instead, to stop exactly that strand; it ranked the harms backwards.
  (That
  draft is never covered by the pending-create hold in either ordering — the hold is
  keyed on the local id. The ordering decides whether the body is still *reachable*,
  not whether it is protected from that sweep — the checkpointed window has its own
  server-id suppression there, and this branch is about the state after the checkpoint is
  cleared.) Move-then-clear is self-healing across a kill between the two writes;
  clear-then-move reproduces the very loss it closes. Guarded on the local draft
  being absent, or a `serverID` draft that is the *user's* work would overwrite it.
  **Both of those re-checks are keyed on the *local* id, and the migration writes under the
  *server* id — so it defers on that side too.** A checkpointed record is withheld
  from `pendingLocalDocuments`, so the local row disappears and the server document
  returns in an ordinary list fetch, indistinguishable from any other: the user can
  open it, type, and have a save on the wire under `serverID` while a local-id-only
  guard sees nothing. Migrating then overwrites that draft (dropping its
  `lastPushedMarkdown` and conflict stamp), replaces its `queued` keystrokes, and
  records a conflict against an in-flight save — which the conflict invariant
  forbids. So it also bails on an open editor, an in-flight or queued save, or a
  draft under `serverID` that is provably the user's (**a server-id draft is *ours*
  only once the local one is gone** — that is what defines the partial-migration
  window — note a death *between* the two draft writes leaves **both** present, so
  that window defers rather than migrating). Deferring clears itself only for the
  **both-drafts** guard, where the same pass's `runSyncPass` pushes that draft and
  `finish` removes it; `runSyncPass` skips a document with `inFlight`/`queued` set, so
  `finish` alone drains those. The migration
  waits for the **next** trigger though — `finish` does not kick the funnel and the
  `repeat` loop only re-runs on `needsAnotherSyncPass` — so a foreground, a
  reconnect, or the editor release completes it; releasing an editor on the
  **server** id kicks the funnel for exactly that reason. **Two** shapes never clear
  themselves — a `.failed` push, which `runSyncPass` skips, and a recorded
  **conflict**, which waits on the user and (unlike the in-memory `.failed`) is
  persisted on the draft, so it is the more durable of the two. A `queued` slot on
  its own is *not* one of them: filled behind an in-flight save, `finish` drains and
  starts it, and the obstruction goes with no trigger — the self-perpetuating queued
  slot *is* the conflict hold. Both bodies stay on disk, so this costs the sync,
  never the content.
  **An empty local body is never offered as a conflict** — with nothing local to
  contribute, "Keep my version" would PATCH `""` and wipe the document, so the
  migration adopts the server — **title included, writing nothing back.** (Its discharge of
  any conflict for that id rests on having removed every local trace, which is false when the trace is an unflushed dirty screen — see the owed list
  in `docs/offline-and-sync.md`.) The test is
  **canonical** emptiness, not absence and not a raw `isEmpty`: the seed draft is
  present-and-empty, so a nil check lets a created-renamed-never-typed document through,
  and a raw check lets a `" "` body through — both arming the very "Keep my version"
  wipe the branch exists to prevent. Two
  attempts to preserve a local rename there were both wrong: pushing the server's
  own markdown back to carry it re-encodes via `MarkdownYjs`, where a co-author's
  table is an `.unknown` block that round-trips as literal paragraphs (the app's
  only full-overwrite of content no local user authored); and a title-only PATCH
  writes a name **nothing here can show is the newer one** — it falls back to the
  server's own for a never-typed-into document, and the branch only fires once the
  server has a body, i.e. after
  elapsed time in which a web rename is at least as likely. Accepted residual: a
  rename made here on a body-less document is lost when the server has moved on.
  **No failure strands content**: transport/5xx/
  `.sessionExpired` retry later; a failed sub-page create **probes the parent** and
  promotes to a root only on the probe finding the parent **gone** (404). Not a bare 403
  — an ancestor-access recompute 403s transiently and would 403 the create too, the same
  reason the resume path drops a checkpoint only on `.notFound`; a 403 probe is terminal
  instead, since the create error is non-retryable and still owes an end state. A
  reachable parent means the create itself was rejected: also terminal, as the root path
  treats the same error. **`.routeNotFound` returns before any of this, root or sub-page**
  — a missing route is a fact about the server, and the probe tests `documents/{p}/`, a
  different path from the one that 404'd. `abilities.childrenCreate` is deliberately not
  consulted: it decodes `?? false`, so absent and denied are indistinguishable, and both
  reach the same terminal outcome anyway. Anything else rejected
  on the merits goes `.failed`, which stops the retry loop but is **not** reachable
  by the reading surface's "tap to retry" (`NativeEditorOpen.saveNow` no-ops while `pendingSave` is
  non-nil, which a local document with content always has), so a relaunch is the
  escape until the UI offers a create-specific one. **The one rejection that is
  persisted is `.decoding`**, which arrives *after* a 2xx: the server very likely
  built the document (`.decoding` proves 2xx-and-unreadable, not 201-created — a
  gateway answering `200` with HTML created nothing) and no checkpoint could be
  written, the id having been in the body that failed to decode. So the in-memory
  rule would POST and abandon another every launch —
  the `is_favorite`-as-required-`Bool` incident, on a loop. It stamps
  `replayBlockedAt` **scoped to the app build** (`isReplayBlocked(forBuild:)`);
  a blanket block would make that same incident unrecoverable by *shipping the
  fix*, which is worse than the littering it prevents. A stamp from another build
  is spent, so a fixed build retries once, and the gate excludes blocked records
  so they cost no `/users/me/` round trip either.
  **A resume takes its baseline from `formattedContent`, never from `document`**
  (it calls both — `document` only feeds the list caches). The latter carries no
  body, so using it stamped `markdown: ""`, asserting an empty server nothing had
  checked; an *unchecked* `""` is provable only on the fresh-POST path. (Distinct from
  the diverged baseline's `""`, which comes with a nil clock and asserts nothing about
  the server — see above.) And because a resume can
  find a body that arrived while the document sat checkpointed — live and editable
  on the web — the migration **records a conflict** when the server's body differs
  from ours (compared canonically) instead of pushing. Recording it *first* is what
  makes that work: the record is already gone by then, so an unrecorded conflict
  would let the enqueue go straight to `start` and full-overwrite the server's body,
  whereas with one recorded the same enqueue takes the ordinary hold and the pill
  asks the user.
  **The seed draft carries no `DraftBaseline`, and the replay must stamp one.**
  Nil is the only honest value at mint time (there is no server state yet), but a
  baseline-less draft routes to `draftSyncDecision` rule 3's 120 s tolerance — and
  the moment a create POST lands, the new document's `updated_at` is *now* while
  the draft's is hours old, which is the point of creating offline. Rule 3 would
  answer `.discardServerWins` and raise a false conflict against the empty document
  the POST just made. **But it must say what the body *descends
  from*, not what was observed** — where those differ, stamping the observation is
  self-defeating: a diverged resume would hand `draftSyncBodyDecision` rule 2 a proof
  (`serverUpdatedAt <= baselineDate`, trivially true of the state it was copied
  from), so the next revalidation answers `.push(.descendsFromBaseline)`,
  `releaseConflictIfProven` clears the conflict the migration just recorded, and the
  held save full-overwrites the co-author **by way of** the conflict meant to stop
  it. Diverged, the baseline is therefore a `nil` clock and an empty body — what an
  offline body actually descends from — which re-reaches `.conflict` while staying
  non-nil so rule 3's clock-tolerance fallback never runs. **The baseline is not the only proof that has
  to be withheld.** Rule 1 (`serverHoldsOurLastPush`) is consulted *before* rule 2, and
  `enqueue` stamps the draft's `lastPushedMarkdown` from
  `lastConfirmedPushMarkdown[serverID]` — which can hold the very body just conflicted
  against, since a checkpointed document is met under its server id and the user's save
  there may already have landed. So the diverged path clears that map entry too;
  otherwise the honest baseline is never reached and the held save overwrites the
  co-author anyway. The general rule: **the migration must withhold every proof, not
  just the baseline.** (One benign exception to "forever": if the co-author *empties*
  the document first, rule 2's body tiebreak matches `"" == ""` and releases — their
  deletion is undone, but the server held nothing.) Undiverged it is the server state
  it actually **observed** — the create response
  on a fresh POST, where `markdown: ""` is provable, and a `formattedContent` fetch
  on a resume, where it is not.
- **A document deleted while the server is out of reach is queued as a *tombstone*, and
  every other pipeline is held off that id until it lands.**
  `PendingDocumentDeleteStore` (`dev.llun.Schrift.pendingDeletes` + quarantine, sticky
  `holdsUnreadableData`, backup-included, survives sign-out) records
  `PendingDocumentDelete { documentID, requestedAt, serverOrigin, ownerUserID }` keyed by
  the bare `<document>` id while no other tombstone shares it (so an earlier build's Undo can
  still remove it) and `<server>|<owner>|<document>` only on a collision, re-keyed on every
  read and write from their own stamps without writing on launch, keeping the newer
  `requestedAt`; mirrored
  into the coordinator behind the observable `pendingDeletesVersion`. **`documentID` is
  always a *server* id** — that is what keeps tombstones and create records from ever
  describing the same thing, since a create record names an id the server has never seen.
  A document that exists only here has nothing to DELETE, so `OptionsViewModel` completes
  that case locally and never mints one; a *checkpointed* record is tombstoned under its
  `syncedServerID`.
  **Three predicates, splitting UI, session gates, and device-wide protections.**
  `isListablePendingDelete` is scoped to `(serverOrigin, currentUserID)` and is what rows,
  the editor banner's Undo (`canUndoPendingDeleteForThisDocument`) and `cancelPendingDelete`
  use — so the strikethrough and Undo appear if and only if Undo can act on that tombstone.
  It reads `pendingDeletesVersion` first, which is what makes a row strike (and
  un-strike on undo) without a list fetch. `isPendingDelete` is scoped to `serverOrigin`
  and the signed-in account, failing closed when `signedInUser.userID` is nil (as
  `checkpointedRecord(forServerID:)` does) and for a nil-owner tombstone (which
  `checkpointedRecord` would not match), so another server's or another signed-in account's
  tombstone never blocks this session's pins, moves, subpages or saves. It is also the
  editor's gate (`EditorViewModel.isDocumentPendingDelete`): the banner shows whenever it
  holds, Undo only where the scoped predicate does.
  `hasPendingDeleteOnAnyServer` is device-wide and reserved for protections only (replica
  keep-sets, open-editor sync kicks, refusal cache guards).
  **Queue time never reads `isOffline`** (a read/control availability signal, so wrong
  in both directions): `retryableSaveFailure` plus a known `ownerUserID` queues, anything
  else keeps the error, and an unattributable deletion errors rather than silently going
  nowhere. Both server-addressed branches take the split — note the *common* checkpointed
  delete arrives through the **plain** one, since a checkpointed record is met under its
  server id — and the plain branch also gained the `.notFound` carve-out the checkpointed
  one always had. The queued path clears nothing local; see `handleDidQueueDelete` under
  the conflict-lifecycle rule below.
  **Five suppressions, each for a named failure.** `runSyncPass` skips a tombstoned draft
  pre-fetch and restates `isPendingDelete` (and `deleteStoreUnreadable`) in both the
  404/403 catch and the `.discardServerWins` branch so a tombstoned draft is never marked
  failed or stamped with a conflict while the deletion is cancellable or unknown. `runCreatePass` holds a record whose `parentID` is tombstoned — that parent is
  a *real* server document, so the POST would **succeed** and file a new sub-page into
  something about to be deleted — and refuses to resume a record whose `syncedServerID` is
  tombstoned, **which is the resurrection guard**: past it the resume reads the expected
  404 as "gone", clears the checkpoint, and the next pass re-POSTs the document the user
  deleted. No `finishMigration` change is needed.
  **`runDeletePass` runs first in the `syncPendingDrafts` funnel**, with its own
  `/users/me/` (not hoisted — that would reorder `runCreatePass`'s gates, several pinned
  by "not even `/users/me/`" tests), the session gate **before** the send (a foreign
  tombstone would take DRF's 403-as-404, which the ladder reads as "already deleted"), and
  an explicit outcome ladder rather than `retryableSaveFailure`, which lumps `.notFound`,
  `.forbidden` and `.routeNotFound` together where here they are three different answers:
  2xx/`.notFound` complete, `.forbidden` is **terminal and gives the document back** (this
  session may not make the deletion, so retrying forever would strike the row through for
  good), everything else keeps the tombstone.
  **The undo can lose its race, and leaving the local side untouched is not enough.** With
  the tombstone gone every suppression is off, so `runSyncPass` — later in the *same* pass —
  finds a draft whose document now 404s (because the pass just deleted it), passes all of
  its guards, and marks it failed under a dead id that can never sync.
  `reviveAsLocalDocument` honours the undo instead, re-minting the document locally with the
  body carried over so the create replay POSTs it — the same recovery the checkpointed path
  already got from its `.notFound` start-over. Accepted: it comes back as a root, under a new
  id.
  **`enqueue` holds for a tombstoned id.** The deleting screen pops and every fresh editor is
  gated at `load()`, but a *second, already-loaded* editor (same document pushed in two tabs)
  goes through neither.
  Both paths that clear a tombstone — `cancelPendingDelete` and the `.forbidden` refusal —
  **unwedge** that slot, because `runSyncPass` skips any document with a non-nil `queued` slot
  and a save left parked wedges it out of the replay for good. They clear it *without sending*:
  `releaseHeldSave` goes straight to `start`, a full overwrite with no reconciliation, and a
  tombstone survives launches so the parked body can be days old. The draft is write-ahead, so
  clearing the slot hands the body back to `runSyncPass` to reconcile normally. Neither touches
  a slot a **conflict** hold owns — that one is the pill's payload.
  `releaseHeldSave` itself refuses for a tombstoned id on the terms it already refuses for a
  pending create, and gained the **conflict** check its two sibling paths to `start` always
  had: safe to omit while `clearResolvedConflict` (which nils the conflict on the line before)
  was its only caller, and a full-overwrite of the co-author the moment a second caller
  appeared.
  **A landed deletion is announced** to every surface that strikes rows — Home, Shared, Search,
  the Pages drawer and the editor's Subpages — as a *fan-out*, since each keeps its own array
  and a single closure would let one subscriber overwrite another. Observers are held weakly
  and pruned (the coordinator outlives every screen), and each drops the row **and invalidates
  its in-flight fetch** — invariant 0b: one issued before the DELETE landed completes after it
  and writes the row, and the cache entry, straight back.
  **An editor whose own document is announced goes terminal**, not merely discarded. Latching
  `isDocumentDiscarded` with no message meant every
  keystroke afterwards reached neither disk, nor server, nor an error — a live Save button that
  did nothing. The revive is the one completion that runs with an editor open, so it is
  reachable.
  **An unreadable delete store withholds the create pass's resume start-over**
  (`deleteStoreUnreadable`) — unknown tombstones disarm the resurrection guard, and a
  re-POSTed deleted document is the one consequence here no later launch can undo. Scoped to
  that branch, not the whole resume: nothing clears the quarantine, so withholding the resume
  outright would strand every checkpointed record on the install permanently.
  **`completePendingDelete` removes the tombstone last** — cleanup first, so a crash
  mid-way re-sends, takes the 404 and finishes idempotently — then fires `onDocumentDeleted`
  so a list holding the row drops it instead of letting it **un-strike** back into looking
  alive. The reverse order has a
  window where the deletion is forgotten while the draft and record survive: the row comes
  back and a checkpointed resume re-POSTs it. Same argument and direction as
  `migrateCreatedDocument`'s "the record is removed last". `DocumentCacheStore
  .removeDocument` never fabricates a list that was never cached (nil ≠ `[]`).
  See [`docs/offline-and-sync.md`](../offline-and-sync.md) for the accepted residuals.
- **The delete/pin ladder lives in one place — `Features/Documents/DocumentActions.swift` —
  and every surface goes through it.** It is the body of the old `OptionsViewModel.delete()`
  moved verbatim, returning `DocumentDeleteOutcome` (`.deleted` / `.queued(serverID:)` /
  `.failed`) instead of setting screen state; `OptionsViewModel` and the three swipe
  surfaces translate that into their own `errorKey`. Extracted rather than copied because
  the ladder had already drifted **inside a single function** (the plain-server branch was
  missing the `.notFound`-reads-as-deleted rule the checkpointed branch always had), and
  because ~70 lines of load-bearing reasoning would otherwise need keeping true in three
  places. **The proof of preservation is that `OptionsViewModelTests` passes unedited — if a
  case there needs changing, the extraction is wrong.**
  **An immediate delete now purges and announces** (`completeImmediateDelete`, the twin of
  `completePendingDelete` minus the tombstone: `purgeLocalTraces` then
  `announceDocumentDeleted`). This is genuinely new, and load-bearing in a way that is easy
  to miss: the editor used to be the only thing that cleaned up after a made deletion, via
  `EditorView`'s `onDeleted` → `handleDidDelete()`, and a list row has no editor. Skipping
  it leaves stale rows everywhere — and worse, **resurrects checkpointed documents**: such a
  document is met from a list under its *server* id, where `isPendingCreate` is false, so
  nothing clears the create record; the next resume takes the expected 404, clears the
  checkpoint, and the pass after that re-POSTs the document the user deleted.
  `purgeLocalTraces` → `discardPendingWork`'s `anyCheckpointedRecord(forServerID:)` branch
  (scoped to `(serverOrigin, signedInUser.userID)`, while device-wide protections use
  `pendingCreates` / `anyCheckpointedRecordOnAnyServer(forServerID:)`) is
  what closes it. Consequently `EditorView`'s `onDeleted` no longer calls
  `handleDidDelete()` for a made deletion — the announcement reaches the screen's own
  `noteDocumentDeleted` → `handleDeletionLanded`, which does that *and* goes terminal, so
  the teardown is identical however the deletion was made. The queued branch keeps
  `handleDidQueueDelete()`; a queued deletion announces nothing.
- **Moving a document is `DocumentActions.move`, and it is the `setFavorite` posture, not the
  delete one: awaited, never optimistic, and with no offline queue.** `POST
  documents/{id}/move/` (`Networking/DocumentMove.swift` in the package) takes
  `{target_document_id, position}` and relocates the **whole subtree in one atomic server
  transaction**, so nothing here walks children. `DocumentMoveDestination` is deliberately
  asymmetric — the endpoint has no "no parent" target, so promoting a document to the top
  level is expressed as filing it *beside* an existing root (`.root(siblingRootID:)`,
  `last-sibling`), while `.under(parentID:)` is `last-child`. A **local** document needs no
  target: `.root(siblingRootID: nil)` re-parents its pending record on the device. Server
  refusals answer **400** (`{"target_document_id": …}`) or **403** (`{"detail": …}`): the picker
  always shows `move_error`, and quotes the structured reason underneath via `APIDiagnosticsLog`
  (`requestFailureReason`, never raw JSON or HTML). A `.notFound` is a plain failure,
  deliberately unlike `delete`'s: "already deleted" is a coherent reading of a 404, but no
  state of the world makes an unmade move already done. The ladder's three states mirror
  `delete`'s, and the middle one matters for the same reason: a **checkpointed** record is
  still `isPendingCreate`, but the document the user means is the server one, so the move
  addresses `syncedServerID` — and `completeDocumentMove` is keyed on that id
  (`Document.identified(as:)` re-keys the row), because every cache entry and list row for
  such a document is written under it. **A synthetic row is dropped rather than re-keyed**:
  every surface that offers Move merges `localDocument(from:)` rows in at read time, and
  `identified(as:)` is precisely the operation that would make a leaked one undetectable — a
  client-minted id 404s on every fetch, a re-keyed one is indistinguishable from a real row.
  **Its record's `parentID` is re-pointed with it**: the POST has landed so nothing re-files
  from it, but the pending *migration* still reads it twice — `insertIntoListCaches` would
  write the document back into the recents cache as a root, and `runCreatePass`'s parent gate
  would hold the migration whenever the *old* parent is tombstoned. That re-point is only half
  the fix, because **`replayCreate`'s resume branch captures its record before two awaits**:
  `migrateCreatedDocument` therefore reads the parent from the **mirror**, not from its copy,
  or a move landing in that window is undone by the migration that raced it. Read it with
  `.map(\.parentID)`, never `?.parentID ??` — a nil parent is the legitimate *root* value, so
  the optional-chained form falls through to the stale copy for exactly the promotion case the
  read exists to fix. (`createPostsInFlight` covers the sibling window on the fresh-POST
  branch; this is the same class of bug on the branch that flag cannot reach.) A document already **queued for deletion** is refused outright: the tombstone
  outlives the move, so the only thing a successful one buys is a document deleted from
  somewhere else. And the picker must use the ladder's own local test (`isPendingCreate`
  **and** no `syncedServerID`), never `isPendingCreate` alone — the looser one makes the sheet
  call a checkpointed document local while the ladder moves it as a server one, after which
  every row in the picker fails. **And the picker re-checks a *local* destination at tap time**,
  because its list is a snapshot: a sync pass can POST, migrate and `removePendingCreate` a
  local destination while the sheet is open, after which its id names nothing anywhere. Nothing
  below that layer can catch it — a dead local id is indistinguishable from a server id, so
  `moveLocalDocument`'s cycle walk simply terminates and accepts — and the document would then
  be filed under an id that does not exist, take the 404, take the probe's 404, and be
  **silently re-rooted** while the user had been told the move landed.
- **A landed move's local settlement is `completeDocumentMove`, the twin of
  `completeImmediateDelete` and deliberately much narrower.** A move is not a deletion: the
  document still exists, so the **content cache and the document's own children level must
  stay** — purging them throws away a cached body and a cached subtree that are still exactly
  right, and blanks the document offline for nothing. What changes is placement:
  `childrenCache.removeDocument` sweeps the row from **every** cached level (the old parent is
  generally unknown — `Document` models no parent), then the row is appended to the new
  parent's level **only if that level was actually fetched** (nil ≠ `[]`, the
  `insertIntoListCaches` rule). **The sweep must run before the insert** or it strips the row
  it just filed. On the root lists, only the **recents** key moves (`removeRecentDocument` /
  `insertRecentDocument`) — never `removeDocument`, which would take the pinned and shared
  entries with it: a favorite is a per-user annotation the server keeps across a move, and
  shared-with-me membership is decided by access. Announce **last**, as both siblings do.
- **The move fan-out (`observeDocumentMoved` / `DocumentMoveEvent`) mirrors the deletion one,
  and its event carries the `Document`** — unlike a deletion, a move gives some surface a row
  to *insert*. The row is **Optional**: a caller holding an id rather than a row (the editor's
  Options sheet) passes nil, and the destination picks the document up on its next fetch
  rather than being handed a row with an invented `depth`/`path`. Four subscribers, and what
  each must do is not interchangeable: **Home** drops the row from `fetchedRecentDocuments` on
  a filing and inserts it on a promotion (both mutate a memo-key conjunct, so no memo trap),
  and **keeps the pinned and search rows** for the reason above; **the drawer** drops the row
  from every level and appends to a loaded destination, but unlike `dropDeletedPage` **keeps
  `children[movedID]`, `expanded` and `failedLoads`** — the subtree moved with the document
  and is as valid as it was; **the editor** adds or removes one Subpages row and otherwise
  **does nothing when the moved document is the one on screen** (its content, drafts, saves
  and collaboration session are all keyed by an id that has not changed, and the screen models
  no parent — the early return states that rather than leaving it to be inferred);
  **Shared and Search do not subscribe at all**, because a move changes placement, not access.
  Every subscriber bumps its own in-flight-fetch guard (invariant 0b) — the drawer blanket-bumps
  `mutations` for *every* loading level and the editor bumps `childrenGeneration`
  unconditionally, because the old parent is not in the announcement and a straddling fetch
  can carry the row either way.
- **Home's move override retires on *fetch ordering*, not on what the fetch says — and that is
  the one place `applyFavoriteOverrides`' shape must not be copied.** `applyMoveOverrides`
  (`Features/Home/MoveOverlay.swift`) folds a move into a recents fetch that predates it, by the
  usual rule (filter, never bump `loadGeneration`). A settled pin can be observed in the
  favorites action, but an unsent pin remains durable even when a fetch agrees; **placement is not
  observable here**: `Document` carries no parent id, and Home's feed is fetched without a
  parent filter, so whether it lists sub-pages is the server's answer to give. Retiring on
  content therefore reads an ambiguous signal as proof and wedges both ways — a filed document
  on a server whose feed *does* list sub-pages would be stripped from the array **and the
  persisted cache** on every load for ever (vetoing a later move back made from the web), and a
  promoted document that is then **deleted** looks exactly like "the fetch hasn't caught up", so
  the promotion branch would re-insert its own stored row indefinitely — resurrecting a deleted
  document into Home *and* the recents cache, past `deletedSinceLoad`, which filters the fetch
  and not the override. So each override records the `loadGeneration` current when the move
  landed: a fetch issued **after** that has asked the server since, so it is believed whatever
  it says and the override is spent. It exists only to protect fetches already in flight.
  The deletion observer additionally drops the override outright, for the window in which one
  is still live.
- **Pin/unpin is durable per server, account and document.** `DocumentActions.setFavorite`
  rejects client-only UUIDs and pending-delete ids before any request. An attributed session
  writes `PendingDocumentPinStore` before publishing its latest intent; repeated toggles
  coalesce by composite key and each receives a unique intent id. `DocumentPinCoordinator`
  belongs to the app-scoped save coordinator, and Home, Options, Shared and Search read its
  scoped overlay instead of writing optimistic flags into the unscoped metadata caches.
  A fetch agreeing with an **unsent** intent must never remove it. The normal sync funnel
  runs pins after deletions; deletion holds replay, undo releases it, and completed deletion
  removes pending, settled and failure pin state for `(serverOrigin, ownerUserID)` only.
  Replay binds `DocsAPIClient.$saveIsCurrent` per pass, verifies `/users/me/` against the
  remembered owner and rechecks owner, sign-in currency, deletion holds and intent after
  every await. An owner
  change or failed verification must honor a coalesced trigger by starting the requested pass
  with the current identity; never discard it through an early return. Transport,
  auth, rate-limit and 5xx errors remain pending; permission, missing endpoint/object and other
  4xx rejections restore the last known server bit and surface the existing pin error key.
  A superseded success advances the latest intent's rollback baseline, never removes it.
  Success/rejection persists a **scoped settled projection** before dropping pending work,
  so an older cache overwrite followed by relaunch cannot undo settlement. Fetch revisions
  protect older responses. A newer Home fetch caches the server answer and releases cached
  membership protection, while the scoped last-known bit remains durable for pagination gaps,
  older subpage metadata and rollback. Home passes an explicit cache-read marker, so live
  Work Offline reseeding matches relaunch rather than treating current caches as stale reads.
  Newer reads reconcile changes made on the web. Work Offline queues pins without
  networking; reconnect, foreground, launch, leaving Work Offline and successful re-login
  resume replay, including when a previously unknown identity is learned. Options receives
  the real navigation row, with cache lookup as a fallback. A landed move updates durable
  Recent fallback placement for `(serverOrigin, ownerUserID)` only, so an outstanding unpin
  cannot reinsert a filed row without touching another server or account's pin. Fresh
  pinned-list membership remains independent of propagated flags; absence from the list
  cannot prove an unpin. Fresh Search/Shared/children flags reconcile settled observations,
  scoped to the owner and revision captured before the request. Projection helpers read
  revision before the unknown-owner guard so identity recovery invalidates every surface.
  The favorites list's version-compatible routing remains in `DocumentEndpoints`.
  Unattributed/preview callers retain the awaited online path and cannot queue offline work.
- **Each Home document renders in exactly one section: Pinned wins, Recent is the residue.**
  The feed is fetched *unfiltered* (`isFavorite: nil`), so the server returns a pinned
  document in both responses and it used to draw twice on one screen.
  `recentsExcludingPinned` (`FavoriteOverlay.swift`) subtracts one list from the other inside
  `recentDocuments`. Three rules travel with it. **Keyed on membership of the rendered pinned
  list, never on `isFavorite`** — the two can disagree, because the pinned list and the
  feed are separate requests (a page pinned elsewhere between them is flagged in the feed and
  absent from `pinnedDocuments`), and the pinned list stops at a cap; a flag-keyed filter would hide it from *both*
  sections, whereas membership can only move a row, never take it off the screen (every id
  removed is drawn by the Pinned section in the same body pass). **Not done server-side with
  `isFavorite: false`**, which would drop pinned documents from `fetchedRecentDocuments` and
  its cache, so an unpin — which only removes the row from `pinnedDocuments` — would leave it
  in no section until the next successful fetch. And the **memo key must carry the pinned
  ids** — at every writer that moves `pinnedDocuments` without moving
  `fetchedRecentDocuments`, which includes writers that assign the recents array a
  **value-equal** copy, since those leave the `fetched` conjunct satisfied.
  `applyingFavoriteFlag` returns one whenever the row's flag already matches — reachable by
  pinning a stale `searchResults` row against a feed the server already flags, where without
  the conjunct that row renders in *both* sections, i.e. the bug this whole bullet is about;
  `removeAll` returns one for an id the feed lacks, harmlessly, the filtered answer being the
  same either way. Work Offline reseeding must also retain durable pending pins
  (`testAPendingPinSurvivesAWorkOfflineReseed`); rendered membership still belongs in the
  memo key when raw arrays are value-equal. Recent pages, and while a next page exists its
  section stands with only the end row, so a user whose whole first page is pinned can still
  load the documents after it. Note what the subtraction does *not* change: Home's top row was already
  `pinnedDocuments[0]` whenever anything was pinned, since `DocumentListView` has always drawn
  Pinned above Recent.
- **`abilities.move` / `destroy` / `childrenCreate` gate the affordances, `abilities.favorite`
  does not.** Move, Delete and Add a subpage are offered only where the server says they are
  allowed, because showing them to someone who can only read is the thing being fixed — and
  `move` is its own right there (owner or administrator), so it is **never** read off `update`,
  which an editor holds: the same reading `canUpdate: pinRow?.abilities.update == true` has
  always made for the editor. Where there is no row to ask, all three are hidden. The
  residual is the decoder: these keys are `decodeIfPresent(...) ?? false`, so a serializer
  that omits one reads as denied and the action disappears — except `move`, which reads
  `accesses_manage` (granted to the same owners and administrators) when absent, so a row
  cached before `move` was decoded keeps Move for an owner — the same false negative `update`
  and `mention` already carry, and the reason a **locally-created** document (whose
  `destroy`/`childrenCreate` are false *on purpose*) is offered both by `isLocalDocument`
  rather than by its dictionary. Pin stays ungated on `favorite` for the same reason: the
  remaining gates are `isLocalDocument` and `isDeletePending`.
- **Drafts carry the replica bytes.** Native drafts reference the scoped
  `ReplicaStore` checkpoint/journal through optional `PendingDraft.replica`; large bytes
  stay out of UserDefaults.
  This bullet is the one place the raw draft's constraints live (`docs/architecture.md` and
  `docs/offline-and-sync.md` only point here):
  - The field stays **Optional-on-decode**, even with `PendingDraftStore` quarantine — the
    standing rule in the on-device create bullet ("every field added to
    `PendingDraft`/`DraftBaseline` must stay Optional-on-decode").
  - The draft **keeps `markdown`** beside the bytes: `draftSyncDecision` compares canonical
    markdown, and the classic paths still need a body.
  - The bytes are resent **only while the draft's markdown is canonically equal to their
    projection** — the same `canonicalMarkdown` test `draftSyncDecision` uses, not byte
    equality — **and** the scope/format/generation/revision matches the verified raw store.
    **Every `PendingDraft(...)` reconstruction** in `DocumentSaveCoordinator` (nine
    today: `enqueue`'s whole-draft rebuild — the trap the conflict-stamp carry rule already
    guards — plus the conflict stamp, `adoptServerTitle`, `finish`'s stamp,
    `commitResolvedAttachment`'s in-place draft rewrite, and the rest) must preserve/update
    raw provenance or hold the operation. They have been audited in the component checkpoint;
    the classic `.push` path must never flatten a raw-owned draft.
  - The bytes are document content: **never logged**, and they follow the draft's existing
    store policy — backup-included and **retained on sign-out**, never purged with the content
    cache. Native references stamp account/server/org/document identity, and the raw sender
    checks the current account. The open route rechecks the sign-in generation and
    account after every await (slice B); classic drafts still have no owner stamp.
  - **The owner marker outlives the draft.** `ReplicaOwnershipStore` (UserDefaults,
    versioned and checksummed, `origin|documentID` → scope) is written before any replica
    file. While it names a document, `enqueue` refuses every classic save and
    `NativeEditorOpen` restores the replica (read-only when
    the user cannot edit). A
    quarantined replica, another account's replica, corrupt marker data, or replica files
    without marker data all open read-only; never "not owned". `ReplicaStore.remove`
    clears it after the replica is unreachable; the only other clear is
    `clearNativeOwnership` for a marker with no replica and nothing unsynced, and the
    only rebuild is Profile's `repairReplicaOwnership`. Read ownership through
    `DocumentSaveCoordinator.nativeOwnership` / `replicaStore`, never a second store
    instance, and never fall back to `UserDefaults.standard` in tests.
    **Known limit:** if a server document created offline is discovered via a concurrent
    list refresh and opened/edited before the create `POST` checkpoints `syncedServerID`,
    seeding a non-empty unmigrated server-scoped replica makes `migrateLocalReplica` refuse
    with `alreadyExists`, halting migration and leaving that document read-only until
    resolved.
- **yhub framing sits beside Hocuspocus.**
  `CollaborationWireProtocol(config:)` selects `.yWebSocket` when
  `ServerConfig.usesCollaborationYDocServer`, otherwise `.hocuspocus`. The transport alone
  adds/removes the document-name prefix; the session shares `SyncMessage` and
  `AwarenessCodec` payload handling. y-websocket uses type 0 sync (step 0/1/2), type 1
  awareness, and type 3 query-awareness, with **no auth message**; Hocuspocus's type 4
  SyncReply is not a y-websocket sync frame. The empty awareness keepalive (`AQEA`) is
  valid and leaves peers/replica unchanged. The endpoint is
  `/collaboration/ws/v1/{org}/{lowercase UUID}` with no trailing slash: use
  `CollaborationEndpoint`'s API-origin scheme/host/port and explicit `Origin`/cookies.
  Only the validated org comes from config (the Networking rule above), never its host.
  y-websocket awareness nests the name/color in `user`; Hocuspocus keeps its flat shape.
  **A writer renews its awareness every 15 s with a strictly higher clock** (y-protocols'
  `outdatedTimeout / 2`); peers drop a state not renewed for 30 s, so a single announce made the
  web show us for ~30 s at most. The query-awareness reply also bumps the clock, since an equal
  clock does not refresh a peer's timer. The renewal stops on stop/disconnect; readers never send it.
  The awareness clientID is the session's own random id, not the replica's `YDoc.clientID`:
  yhub relays any id and the web never joins the two, so they need not match.
  The native editor passes **`Document.abilities.update`**, never inferred link role, into
  `nativeLiveCollaborationEligible` (both navigation surfaces already carry the document as
  `pinRow`). Missing metadata fails closed. Readers receive/project updates but publish no
  awareness (including replies to query-awareness) and cannot broadcast edits. Retain
  permission across suspend/resume. Reconnect answers a server's step1 with the retained
  replica's step2 diff, **including the delete set**: a deletion-only suspended edit does not
  change its state vector and must still reach the server. Do not gate state replies on
  replica health. Readers send none: a reader must not publish, whatever its replica holds.
  The native editor's `NativeCollaborationBinding` owns the replica, the session and the
  reconnect backoff; `DocumentCollaborationManager` only dials the socket
  (`nativeTransport`) and holds our awareness.
  A server permission change mid-session is not re-read by the client; the server
  enforces write permission.
  **Switch-on evidence:** on the real yhub server, snapshot and live sync for a document
  filled with every web block were byte-identical; Schrift's core re-encoded them
  identically to yjs 13.6.33; the web cursor arrived as y-prosemirror relative-position
  JSON and resolved correctly; off-main decode passed.
- **The 404/403 refusal and `.discardServerWins` branches have a third suppression, keyed on the *server* id.**
  `isPendingCreate` covers the local id only, so it misses the draft the migration writes
  under `serverID` before removing the local one — which in that window is the **only
  copy**. Both branches therefore also skip any id a checkpointed record
  is waiting to migrate onto. Only those branches, never the push: the push is what clears
  `finishMigration`'s both-drafts guard.
- **A photo picked with no network becomes a placeholder image block, and a
  *content-keyed* save hold is what keeps it off the wire.**
  `PendingAttachmentStore` mints `schrift-attachment://<localID>` and stores the prepared
  image beside the record (UserDefaults records + files under Application Support
  `dev.llun.Schrift/PendingAttachments`, **backup-included** — until the upload lands
  those bytes exist nowhere else, so this deliberately omits
  `DocumentContentCacheStore`'s `isExcludedFromBackup` line and has **no eviction**;
  `contentCacheEvictions` selects by recency and here would delete the only copy of a
  photo still on screen). Records follow the *create* store's corruption discipline —
  quarantine-on-detect plus a **sticky** `holdsUnreadableData`, now also used by
  `PendingDraftStore` — because the first write after a corrupt
  read would otherwise rebuild the blob and leave every surviving placeholder
  record-less, each one holding its document's saves with nothing left to explain why.
  Every field added must stay Optional-on-decode.
  - **The scheme is allowlisted in `parseImageLine`** (the only non-http scheme that
    classifies) so a queued photo is a real `.image` block: `addsImage` verifies an
    insert by re-parsing and counting image blocks, and an `.unknown` block would both
    fail that check and drop the document out of incremental-save eligibility.
  - **What keeps it off the server is `markdownReferencesPendingAttachment`**, asked of
    the markdown a save is about to push at every path that can reach `start`:
    `enqueue`'s park (a fourth disjunct beside pending-create/conflict/in-flight, and a
    third in the `.pendingSync` stamp — that one additionally gated on nothing being
    in flight, since this is the first hold that can co-occur with a real save on the
    wire), `releaseHeldSave`, `finish`'s queued restart, and
    a pre-fetch skip in `runSyncPass`. **Keyed on content, never on the store** — a store
    that cannot be decoded stalls the replay instead of leaking a placeholder — and
    because each gate parses the save in front of it, a document with *two* queued photos
    releases only when the last one lands, with no per-record bookkeeping.
  - **The replay is `runAttachmentPass`**, in the coalesced funnel between the create
    replay and the draft replay (after creates — a photo in a locally-created document
    has no server id to upload against; before drafts — the upload is what releases the
    hold). Two-phase like the create replay: the resolved URL is checkpointed onto the
    record **before** any rewrite, so a death between the two resumes at the rewrite
    instead of uploading a second copy. Everything after the upload is **one synchronous
    main-actor turn with no awaits** (draft, queued slot, open editor, record removal,
    re-enqueue), because an open editor can flush at any suspension point with blocks that
    still name the placeholder — a split rewrite could drop the record and then have that
    flush reintroduce a placeholder nothing can resolve. The hand-back is a
    **re-`enqueue`, not a release**: nothing can rewrite a parked `PendingSave` in place,
    `enqueue` re-derives every hold from the content, and a draft left by a previous
    process has no parked save to release at all. A rewritten queued slot is rebuilt
    **classic** — CRDT bytes still encode the placeholder and
    `start` prefers them. Gate order per record: re-read the mirror → session scope
    (origin+owner, failing closed; a foreign record is kept, silent, and **never
    collected**) → collection *before* the failure skip (else a failed record for a
    deleted document is never cleaned up; deferred while an editor is open) → terminal
    skip → parent-create gate. `migrateCreatedDocument` re-keys these records **before**
    `removePendingCreate`, beside the children re-key and for the same reason.
  - **Native records (PR13b) are not this pass's:** they carry `native` and no placeholder, so the
    classic collection would delete them; the pass hands each one whose owner is the signed-in
    account to `runNativeAttachment` (the PR13b bullet) and moves on.
  - **Photo and File insertion are both un-gated.** The native editor's slash
    menu and media inspector insert the block and queue its bytes at once, online
    or offline (`NativeMediaUploads`); the coordinator uploads when it can. A
    local document (no server id) is refused with a notice, since there is no
    document to upload against.
  - **Rendering branches ahead of `MarkdownImageView`** at both surfaces: a placeholder
    can never match an http(s) origin, so `imageLoadPolicy` would fail closed to a
    tap-to-load card whose host is a UUID. `PendingAttachmentImageView` reads the bytes
    from disk and never issues a request; its `.missing` state is the escape hatch for a
    record-less placeholder (the only way to clear that hold is removing the block), and
    the display is owner-scoped so one account never sees another's photo.
  - **The rewrite is keyed on the record, not on the placeholder's spelling.**
    `pendingAttachmentID` accepts a trailing slash and either case, so the predicate
    treats those as the same photo; a rewriter matching the canonical URL byte-for-byte
    would hold a document it could never release. The rewriter also splits lines exactly
    as `parseEditorBlocks` does (CRLF *and* lone CR), for the same reason — disagreeing
    about a line boundary is a permanent hold, not a cosmetic difference.
  - The predicate **parses**; a substring test would hold a document's saves because
    someone quoted the scheme in a code block, where there is no image leaf to delete and
    therefore no escape from the hold. The `contains` check is only a fast path.
  - `runSyncPass`'s skip is **load-bearing, not an economy**: the `.push` branch would be
    held by `enqueue` anyway, while `.conflict` or `.discardServerWins` would record a
    conflict before attachment replay uploads and rewrites the placeholder.
  - `releaseHeldSave` also gained a **conflict** guard, as defence in depth rather than
    as any path's primary gate: nothing can rewrite a parked `PendingSave` in place, so
    the attachment replay re-`enqueue`s the rewritten body (which re-derives every hold
    from the content) instead of releasing this slot directly. It earns its place anyway —
    this is one of the three ways to reach `start`, and a document can pick up a conflict
    while a photo sits queued offline, where releasing would full-overwrite a diverged
    server body from a background pass with no pill answered.
  - `saveMarker.hadPendingSave` stays `inFlightContent != nil`: a parked save is not on
    the wire. Do not "fix" it to consult `pendingSave` — that wedges "keep the server
    version", which is the lesson the conflict hold already paid for.
- **Draft replay is `syncPendingDrafts()`, and it is repeatable** — the funnel for
  the reconnect (`ConnectivityMonitor`), foreground and launch triggers.
  `recoverDrafts()` is just the once-per-process launch wrapper over it. An overlapping
  trigger is **coalesced, not dropped** (a reconnect landing mid-pass would otherwise be
  lost until the next foreground cycle). Because it now runs on documents the user is
  *looking at*, three things follow: it **skips a `.failed` draft** (a retry candidate
  whose "Couldn't save" affordance is on screen); a beyond-window **`.pendingSync`** draft
  is never discarded: a native one is merged, a classic one **recorded as a conflict** (skipping it silently stranded it —
  never pushed, never discarded, no pill, so the only escape was a retry tap that
  overwrote the newer server copy unasked); and a stale **legacy** (baseline-less) draft
  is never deleted by `runSyncPass` — `.discardServerWins` records a conflict on both
  launch and mid-session passes so the user chooses Keep mine / Keep server, and a
  404/403 marks a waiting classic draft `.failed` rather than deleting it (matching native
  drafts). The native route records the same conflict through `enqueue` when it
  opens a stored draft first.
- **A failed save is classified, not just failed.** `retryableSaveFailure` routes a
  transient/transport failure (offline, 5xx, rate limit) to **`.pendingSync`**
  ("Saved on this device · syncs when online") rather than the hard `.failed` reserved
  for a save the server rejected on the merits. `.sessionExpired` is *not* retryable.
- **Draft-vs-server reconciliation is `draftSyncDecision`** (`DraftSyncDecision.swift`),
  not a bare clock comparison. In order: (1) the server body still equals what we last
  pushed (`lastPushedMarkdown`) ⇒ the last writer was us ⇒ `.push`; (2) the draft carries
  a **`DraftBaseline`** and the server hasn't moved past it (by timestamp, or the body
  still equals the baseline body — a web *rename* bumps `updated_at` without touching
  content) ⇒ `.push`, otherwise ⇒ **`.conflict`**; (3) no baseline (a legacy draft) ⇒ fall
  back to `pendingDraftClockTolerance` (120 s added to the draft's client timestamp;
  within the window the draft wins, beyond it `.discardServerWins` is returned, which
  `runSyncPass` records as a conflict rather than deleting the draft). A native draft
  (`mergesBody`) never gets that or a body `.conflict`: both become a merging `.push`. **A
  baseline-carrying draft is never silently discarded** — the tolerance rule is only the
  legacy path.
- **A native draft's text conflict is merged and told; every other conflict is *asked
  about*.** A replica save sends Yjs updates, so `draftSyncDecision(mergesBody: true)` pushes
  on `.mergesWithServer` and `hasMergedNotice` drives one toast after the text lands. That
  evidence says nothing about content: never release a recorded conflict on it. Two different
  renames, and any classic draft (whose save overwrites), still conflict.
- **A recorded conflict holds every save.** `.conflict` records a `SyncConflict` (the server's
  `updated_at` only — no server markdown, so "keep the server" must re-fetch), which
  makes `enqueue` **hold** the push: it writes the draft and the queued slot but starts
  no save, so an autosave can never overwrite the conflicting server copy unasked. Both
  detection sites record it — `syncPendingDrafts` and `enqueue`'s own decision when the
  native route opens a stored draft, *including* the `.pendingSync`/`.failed` early
  return, or a "tap to retry" would push over a web edit the app had already fetched. `resolveConflictKeeping‐
  Local` releases the held push **and advances the draft's baseline** to the server state
  the user chose to overwrite (or a failed push would re-detect the identical conflict
  forever); `resolveConflictKeepingServer` is the one sanctioned discard and **fetches
  before it discards** (a failed fetch must not cost the user the only copy of their
  work). Every purge path (`discardPendingWork`, `suppressLocalWriteThrough`,
  `handleDidDelete`, the create migration's **adopt-the-server** branch, which deletes
  every local trace for that id, the replay's **start-over**, whose id is now dead, and
  `completePendingDelete`, which runs `discardPendingWork` first for exactly this reason)
  clears the record, or the enqueue-hold
  wedges the document's save pipeline permanently. **`handleDidQueueDelete` is the one
  sanctioned non-clearing sibling** — a *deferral*, not a purge: it makes the screen
  terminal for a deletion that is queued and still cancellable, keeping the draft, the
  record and the caches because those are what the undo restores. It cannot wedge
  anything, because nothing can enqueue for a tombstoned id (the sync pass skips it, the
  create pass will not resume onto it, and the screen is on its way out), and it is
  discharged by exactly two terminals: the undo, or the completion. **Invariant: a conflict is only ever recorded with no save in
  flight** (`enqueue` holds whenever `pendingSave != nil`, so the native route cannot
  record during a save; `syncPendingDrafts` guards on both; the **create
  migration** holds by an explicit check, *not* by the tempting argument that the
  id was just minted — it only records on the **resume** path, where the id may
  come from a previous process, may have returned in an ordinary list fetch since,
  and may already carry a save this process started, so what holds it is
  `finishMigration`'s `guard inFlight[serverID] == nil, queued[serverID] == nil`
  immediately before the record),
  which is why
  `SaveMarker.hadPendingSave` asks whether a save *reached the network*
  (`inFlightContent != nil`) and **not** `pendingSave(_:) != nil` — the held slot is
  never sent, and counting it wedged "keep the server version" permanently.
- **The conflict record is persisted with the draft** (`PendingDraft.conflictServerUpdatedAt`,
  rehydrated into `conflicts` in the coordinator's `init`). An in-memory-only record meant a
  conflict the app had already *detected and shown the user* evaporated on process death: on
  the next launch the editor renders the stored draft synchronously and unblocks editing
  **before** any revalidation returns, so a Done tap reached `enqueue` with no hold in force
  and full-overwrote the body the user had just been warned about. `enqueue` rebuilds the
  whole draft, so every draft write must carry the stamp forward or the next keystroke erases
  the hold.
- **The conflict record's lifecycle is an invariant, not a detail: a record is meaningful
  *only while local work exists that would overwrite the observed server body*.** Record it
  the moment such work appears; release it the moment it is gone. Both halves are
  load-bearing, and both were got wrong before they were stated: recording where there is no
  local work (entering edit mode) leaves a **phantom** pill and an enqueue-hold that nothing
  clears and whose "Keep my version" has nothing to push; failing to release a record that
  has become moot (the co-author reverted, the user discarded, our own push landed) **parks
  every future save for that document forever** behind a question with nothing left to ask,
  and leaves a destructive "Keep the server version" armed against unrelated new work. So:
  `enqueue` records only when the draft carries local work that would overwrite the
  observed body; `clearResolvedConflict` clears when the user answers; and a `.push`
  decision clears at the other sites — `.discardServerWins` is **not** "no conflict", it is
  rule 3 firing for a legacy draft the server has moved past, which `runSyncPass` records.
- **Detection runs when a save settles too**, not only in the replay. A revalidation
  that lands while a save is on the wire is observed, and `finish` decides on it once
  the save settles — before anything can push — so a queued offline draft whose
  revalidation proved the server had moved on cannot be full-overwritten by the next
  save. Detection there is gated on the content not having landed (if it did, the
  server holds our body and comparing would manufacture a false conflict against the
  user's own writing) and feeds rule 1 from
  `DocumentSaveCoordinator.lastConfirmedPush(documentID:)` — **not** from the stored
  draft, which is nil right after a save lands and would make our own just-pushed body
  read as a diverged server and raise a false conflict against the user.
- **A held save must never read as a saved save — while editing either.** A push can be
  held *mid-session*, so the surface the user is actually looking at while typing is the
  native editor's save-status row (`SaveStatusIndicator`), not the reading caption. Its
  pure resolver `saveStatusDisplay` applies the same precedence rule 0 as `syncCaption`:
  a recorded conflict outranks the save state, because nothing is being sent and **no
  affordance here can send it** (`NativeEditorOpen.saveNow` re-enqueues straight back into
  the hold). It shows a passive "Saved on this device" (`cloud_off`) rather than
  "Saving…"/"Saved" — which would claim a sync that is not happening — and offers no
  `.failed` "tap to retry", which would only re-park. The conflict pill (rendered during
  editing too) stays the sole affordance. On iPhone and iPad a **failed** save also pins its
  "Couldn't save · Retry" above the page (`EditorBannerStack`) in place of the header, which scrolls away;
  the Mac's title bar never does. `nativeSaveStatusDisplay` adds the native
  route's own unsent-edits case: journaled edits the debounce has not handed over yet
  offer the tap that sends them now while online, and read as saved on this device
  offline.
- **Only saves that carry a title PATCH it, and title reconciliation follows that rule.**
  Classic saves always PATCH the title; native replica saves PATCH the title only when
  `PendingDraft.hasPendingTitleEdit` is `true` (a rename made in the app that the server has not
  confirmed yet) or `nil` (an older stored draft decoded without the field). The flag is sticky
  across later body-only saves, queued saves, half-landed retries, relaunches, conflict holds and
  "keep mine" until a title PATCH succeeds; a rename made while an older save is in flight is not
  marked confirmed by that save. Body-only replica saves (`false`) send no title PATCH, pass
  `checksTitle: false` to `draftSyncDecision` (never raising a title conflict and preserving any
  web rename even with a `nil` baseline), and never write an unsent draft title into
  `knownServerTitles` or `DocumentContentCacheStore`. Where a title is checked (`checksTitle:
  true`), title and body stay independent fields: `DraftBaseline` carries the server's
  **`title`** next to its `markdown`, and `draftSyncDecision` returns
  **`.push(title:evidence:)`** — the title the replay must PATCH, resolved by
  `draftTitleOutcome`, never the caller's to pick (the `evidence` is the body half, from
  `PushEvidence`, and rides through untouched). Given the baseline's title `b`, the draft's
  `d`, the server's `s`: `d == b` (only the server renamed) ⇒ **adopt `s`**; `s == b` or
  `s == d` ⇒ push `d`; all three differ (two renames) ⇒ **`.conflict`**; `b`/`s` unknown, or
  the server no newer than the baseline, ⇒ push `d` (so a **titleless legacy baseline behaves
  exactly as before** — nothing adopted, no conflict invented). Adopting a title
  advances the baseline's **title** with it (`adoptedBaseline`) — otherwise a *second* remote
  rename reads as "both renamed" — and the date short-circuit is what makes **"keep mine"
  stick**: `resolveConflictKeepingLocal` advances the baseline's timestamp, so a failed push's
  retry can't re-raise the title conflict the user just answered.
- **The editor must not push a title behind the replay's back.** It **never refetches on
  foreground** (it only flushes) — and foreground/reconnect is exactly when
  `syncPendingDrafts` runs — so a background replay can adopt a rename, push it, and land it
  entirely behind an open screen still showing the old title, whose next flush would PATCH the
  old name straight back. So the native route adopts a resolved title onto the screen and the
  stored draft (`adoptServerTitle`, which rewrites the draft without starting a save) in
  `applyNativeServerContent` and `applyNativeOpenMetadata`; the coordinator tracks
  `knownServerTitles` (a landed save, plus every fetch that clears `mayPredateSave`, via
  `noteServerTitle`); and `nativeEnqueueInputs` prefers an unconfirmed rename on the draft,
  then the known server title. A landed rename advances the baseline's title even while a newer
  one waits, so renaming back to the first title is still a rename.
  An **unflushed local rename** (`hasPendingNativeTitleEdit`) outranks all of them; it is what
  makes a reconcile call two titles a conflict rather than a merge.
- Content is cached on-device in **`DocumentContentCacheStore`** (one JSON per
  document in the signed-in account's folder under Application Support, backup-excluded,
  ≤50 entries per account by most-recent `syncedAt` via file mtime, not counting pages
  downloaded for offline): the cached copy
  backs the reading surface and the native baseline, and the deferred offline-cache
  refresh revalidates silently — content equality (never re-serialized blocks) decides
  whether the fetched body counts as a change at all.
  The coordinator write-throughs the cache on save success; delete and 404/403
  revalidation purge the entry; sign-out clears the store. See
  [`docs/offline-and-sync.md`](../offline-and-sync.md).
- **Offline is editable, and a document can be created offline too.** The reading
  surface's edit gates are lifted; `editorToolbarActions(isEditing:isLocal:isOffline:)`
  gates only Share on availability; Edit/Done stay reachable offline when content has
  loaded. What makes this safe is that the save pipeline was already built for it:
  `enqueue` persists the draft **before** it attempts the PATCH, `retryableSaveFailure`
  routes a transport failure to `.pendingSync` rather than `.failed`, and
  `syncPendingDrafts` replays through `draftSyncDecision` on reconnect/foreground/launch.
  The one entry guard left is the native route's own: a document with nothing loaded
  opens read-only (`.readOnly(.offlineCached)`), never an empty editor — **do not add an
  offline check back**; a document with nothing loaded is the case that guard exists for,
  online or off.
  **Within the editor's own surfaces the dividing line is whether the action POSTs**,
  and it cuts through the editing surface itself: every block transformation is a local
  edit the draft pipeline queues, and so are **photo and file insertion** — the native
  editor inserts the block and queues its bytes at once, online or offline
  (`NativeMediaUploads`). A local document (no server id) refuses the upload with a
  notice, since there is no document to upload against.
  The editor's two **create** buttons are **ungated** — neither on `isOffline` (a failed
  POST falls back to a local document the replay sends later) nor on the parent (the
  replay orders two dependent creates). With no saved server setup they create nothing: "Add a subpage" offline, or either button under
  an unsent parent, shows `create.needs_online`, and a failed POST keeps its own error. Where the parent is itself local,
  `EditorViewModel.addSubpage` and `PagesTreeViewModel.addPage` mint **directly, issuing no
  request** — the POST would address `documents/{local-uuid}/children/` and take a 404, which
  `retryableSaveFailure` correctly refuses to retry, so the transport fallback beside it
  could never fire and the user would be told a possible thing was impossible.
  `EditorViewModel.mergedSubpages` reports a local parent's level as known-**empty** rather
  than nil for the same reason `loadChildren` is gated: the server provably holds nothing
  under an id it has never seen, and nil rendered a bare "Subpages" heading with no rows and
  not even the line saying there are none.
  **This is a rule about the editor's surfaces, not an app-wide invariant — do
  not read it as an inventory.** Several POSTing affordances elsewhere are
  deliberately ungated: Home's **`+`** now creates *locally* under Work Offline or on a
  retryable failure, and errors with `home_error_create` only on a rejection the server
  actually made (or when no account id is known). With no saved server setup it shows `create.needs_online` offline and keeps `home_error_create` on an
  online failure. The three create buttons (Home `+`,
  Add a subpage, the Pages drawer's footer of the same name) are disabled while their create is in flight
  (`isCreatingDocument` / `isAddingSubpage` / `isAddingPage`; a second call returns nil
  without a request, or repeated taps on a hanging POST mint duplicates), and all
  three mint locally with no request whenever `availability.isOffline` (path down or
  Work Offline). Also the Options
  sheet's local actions (including queued Delete), which remain reachable offline.
  Share is hidden in the toolbar and Options while offline; Version history, and Move
  for a document the server holds (nothing replays a move), are disabled with a localized
  explanation. An already-presented Share/history sheet
  is dismissed when availability disappears.
  Two decisions ride with this. (a) **`isOffline` never gates durability or a save
  decision** — it gates chrome (the banner, the `.pendingSync` retry affordance,
  and the document header's `PresenceBar`, via `presentedPeerCount`
  — that was the Options button's presence *badge* until the shared header gave
  both surfaces a bar, and note the gate now reaches the reading surface too)
  and the Home `+`, editor Add-subpage and Pages drawer
  create paths, which read `availability.isOffline` only to skip straight to the
  local mint they would fall back to anyway (durability is unchanged).
  Nothing about whether an edit is kept, queued, or replayed reads it.
  **Availability for editor/Home search controls uses one injected
  `OnlineAvailability`**, reading Work Offline and the live `ConnectivityMonitor`
  path. A satisfied path does not promise a usable server: 401/authentication,
  403/permission, conflicts, save failures, 429 and 5xx keep their existing error
  paths; they never disable controls by pretending the network is offline.
  Home may report a transport load failure through its own offline banner, but
  this historical fetch outcome is not the control-availability signal. A
  **cancelled** load is no outcome at all: Home and Shared return from the load's
  `catch` on `Task.isCancelled` before touching `loadFailedOffline` or the error
  (`URLError.cancelled` reaches them wrapped as `.network`), and their `.refreshable`
  runs `refresh()` in an unstructured `Task` it awaits, so SwiftUI cancelling the
  action's own task cannot fail the fetch (the Share sheet's member list does the same).
  `OnlineAvailability.showsOfflineStatus` adds transport evidence (connectivity-class
  `URLError`s reported by `DocsAPIClient` — a connection that black-holes requests, such as
  plane Wi-Fi without a purchase; a captive portal's TLS failures are deliberately not
  covered — cleared by any HTTP response or any path callback) for **status display
  only** — the editor's offline banner and sync caption wording; controls and
  `permitsResponse` keep `isOffline`, and the pending-sync **retry stays a control**
  (`syncCaption`'s `controlsOffline`), since a control disabled on failure evidence would
  make no request and never recover. **The offline *banners* (editor, Home, Shared)
  additionally debounce that evidence** through `DebouncedStatus`
  (`OnlineAvailability.transportOfflineEvidence`, shown after ~1.5s of continuous evidence
  and hidden after ~1s of recovery; Work Offline, a deliberate choice, is OR-ed in
  *outside* the debounce via `OnlineAvailability.isWorkOffline`, so switching it off hides
  the banner at once), and banners/error text animate in and out (`.snappy`, off under
  Reduce Motion) — display only, never what controls, `permitsResponse` or saves read.
  Home and Shared keep a visible load error across a *silent* reload (cleared on success,
  a new error, a dismiss or a user-initiated refresh; a successful search clears
  `home_error_search`). Each report carries its request's start instant and an
  `.unreachable` that started before the last clearing event is dropped as stale. The save
  status reads `connectionAppearsDown` (path or evidence, not Work Offline, which still
  sends saves). Draft sync fires on `appearsOffline`'s true→false edge; live sockets
  reconnect on the real path edge only.
  Cache/draft restoration precedes the editor's read guard. Uncached offline
  content explains that it must first be opened online (`.unavailable(.offlineNeverOpened)`);
  never show Empty document or Start writing without a loaded body. A cached empty body is valid content.
  The Shared tab follows the same signal: `SharedViewModel` takes Home's
  `OnlineAvailability`, serves its cache with no request or error while
  offline, discards a response whose token no longer permits it, and
  `SharedScreen` keys its load on `availability.token` so a reconnect reloads.
  The regular-width inline field searches the server online and this device's documents
  offline, and says which under the field, so it stays enabled either way — like the pushed
  Search screen (see "Search is on-device first, then server"). Keep the pushed Home Search route and retain its model/query. The
  server half of Search and Quick Access reads are withheld at the VM boundary too; do
  not rely on a disabled view to suppress requests.
  Reads capture an availability token (path and preference revisions) alongside
  their load/query generations. A response crossing offline/reconnect cannot
  install content/results/errors, even if availability has returned before it lands.
  Unavailable transitions stop an uncached editor's spinner immediately, and a
  superseded load cannot stop a newer spinner. Reconnect reloads the same editor
  without clearing unrelated action/save errors or replacing local work.
  **Work Offline still does not hold saves**: write-ahead persistence, conflict
  decisions and replay remain in the save coordinator, independent of read/control
  availability. With that preference on, a save may PATCH successfully while reads
  are withheld. The pending-sync retry caption stays passive under Work Offline;
  foreground/reconnect replay and the editing Save action retain their behavior.
- **A clean copy always ends up showing the server's body.** The native route's
  deferred offline-cache refresh takes no "user initiated" flag: it applies the
  same content rules whether it runs on open, reconnect or a conflict-resolution
  fetch, and only surfaces failures. Applying the fetched **title** while stashing
  the fetched **body** is exactly what produced "remote edits never arrive, only
  the title does" — don't reintroduce it. While local work owns the screen the
  refresh updates the cache and the baseline only (`cacheServerCopy`), never the
  on-screen replica; an explicit "Keep the server version" installs the fetched
  body through `applyResolvedServerMetadataForNative`, which re-seeds the baseline
  and cache.
- **Four invariants keep the full-overwrite save from eating content.** Every one
  was learned the hard way; each has a named regression test.
  0. **Never enqueue a save for content that isn't loaded.** The native route opens
     read-only when nothing is loaded; `becomeUnavailable`/`handleDidDelete` end the
     screen before dropping the content. Without that, a 404/403 landing mid-edit
     could enqueue an **empty document** and overwrite the user's draft with it; a
     *transient* 404 then let `recoverDrafts()` replay that emptiness onto the
     server. `becomeUnavailable` **flushes first**, while the replica still holds
     the edit: `enqueue` is write-ahead, so the user's text lands on disk and
     `recoverDrafts()` replays it if the 404/403 was transient.
  0b. **A purge must survive its own in-flight save.** Both purge sites tell the
     coordinator, or `finish`'s success path write-throughs the content cache and
     recreates what was just removed — on a 403 that is *revoked content
     reappearing on disk*. `handleDidDelete` → `discardPendingWork` (drops the
     draft too); `becomeUnavailable` → `suppressLocalWriteThrough` (**keeps** the
     draft — a 403 revokes access, it doesn't delete the user's unsaved work).
  0c. **A delete is terminal; a 404/403 is not.** Deleting pops the screen, so
     `isDocumentDiscarded` is a latch and gates the save funnels. A 404/403 leaves
     the screen mounted, and every 404 maps to `.notFound` — including a proxy
     hiccup — so `isUnavailable` must **not** gate them. Gating a save on it made
     every funnel silently return on a recovered document while the caption still
     read "Edited just now". **It is discharged by a fetch whose body actually
     reached the screen** — `markAvailableAgain()`, called after the native
     metadata/content application.
  1. **A stored draft is unsaved work.** A save failing mid-session leaves the
     user's only copy in `PendingDraftStore`. `isNativeLocalContentUnsaved` reads
     the draft (and a pending title edit, and a pending save), so the status and
     the reading surface's **"Couldn't save · tap to retry" caption is
     load-bearing** — it is the only affordance that unpins such a document, which
     is why it outranks the offline wording. **Waiting drafts are never discarded
     automatically.** A draft whose save failed *this* session or is queued for
     sync is owned by the on-screen retry/pending affordance, so `syncPendingDrafts`
     skips a `.failed` draft and merges (native) or records a conflict (classic) rather than
     discarding a beyond-window `.pendingSync` one. The comparison mixes clocks —
     `draft.updatedAt` is the device's, `formatted.updatedAt` the server's **last
     write** — so a slow device shrinks the window from the draft's side, and even
     the user's own partially-landed save (content PATCH applied, title PATCH
     failed) can read as "newer".
  2. **Never cache a response that may predate one of our own saves.** A
     revalidation issued while a save was in flight can be answered from the
     server's pre-save state; caching it resurrects exactly what the save
     replaced, and the next save pushes that back to the server. Snapshot
     `saveCoordinator.saveMarker(documentID:)` *before* issuing the fetch and
     check `mayPredateSave(_:)` after — a boolean "was a save pending?" is not
     enough (a save can start *and* settle during the await), hence the
     coordinator's monotonic settled-save count.
- **One inline scanner, not two.** `InlineMarkdown.layout(of:)` partitions a
  block's source into visible `spans` (styled) and hidden `syntax` (the
  complement of the spans, so the two cannot drift), plus its `links`.
  `InlineMarkdown.parse(_:)` — what `MarkdownYjs.encode` feeds on — is a
  *projection* of that same result. The editor's styling and the save path
  therefore cannot disagree about what a `*` means. Do **not** add a third
  engine: the reading surface's `AttributedString(markdown:)` is already a
  second one, and it is the **oracle** the scanner converges on — where they
  disagree, the scanner is wrong.
  Ranges are UTF-16; the scanner walks `Character`s and carries a
  prefix sum, because `NSRange` and grapheme clusters are not the same thing.
  Blocks whose text is literal (`rendersInlineMarkdown(_:)` — code blocks,
  `.unknown`, the leaves) hide nothing and style nothing.
  **`YjsEncoderTests` passing does not, on its own, prove the scanner is
  unchanged** — it builds its `[InlineRun]` fixtures by hand and never calls
  `parse(_:)`, and `MarkdownYjsTests` only checks node names and props. The
  bridge is `InlineLayoutTests.testParseProducesExactlyTheRuns…`, which pins
  `parse(_:)`'s output to the exact runs each golden fixture encodes (mark
  **order** included — it is part of the wire format). Touch the scanner and you
  must keep both halves green, or "the bytes didn't move" is an assumption.
  That gap hid a real divergence for as long as links have existed: yjs writes a
  mark value as `writeVarString(JSON.stringify(value))`, and JS does not escape
  `/`, but Foundation does — so the app emitted `{"href":"https:\/\/x"}` where
  yjs emits `{"href":"https://x"}`. Benign (`JSON.parse` reads both alike) but not
  byte-identical. `linkValueJSON` now passes **`.withoutEscapingSlashes`**; keep
  it, and reach for it in any future `JSONSerialization` output that must match
  `JSON.stringify`.
- **`_` is emphasis, by CommonMark's flanking rule, but only when it stands
  alone.** A `_` is a delimiter candidate only when neither neighbour is a `_`;
  it opens when left-flanking and (not right-flanking or preceded by
  punctuation), and closes under the mirror rule. So `_x_` is italic,
  `**_x_**` is bold+italic (what BlockNote exports), `snake_case` is content, and
  `__x__`/`___x___`/`___` stay literal — the runs-of-two-or-more carve-out is
  what keeps every such document byte-identical. "Punctuation" is CommonMark's:
  ASCII punctuation ∪ Unicode `P*`, spelled out in `asciiPunctuation` — **not**
  `Character.isSymbol`, which would wrongly emphasize `😀_x_😀` and `€_x_€` while
  `a+_x_+a` (ASCII `+`) genuinely is emphasis. Flanking reads the **whole**
  `chars` array, never the recursion's `bounds`: that is why `**_x_**` opens.
  Landing this **changed saved bytes** and required sign-off; before it, opening
  any web-authored italic document and letting it save destroyed the italic and
  wrote literal underscores into the server's text —
  `parse("**_word_**")` returned bold(`_word_`).
- **The app and the server spell italic differently, so `draftSyncDecision` compares
  parsed runs, not spelling — and nothing else does.** `InlineMarkdownWriter` (the native
  shadow, `lastPushedMarkdown`) and the formatting bar write `_x_`; the server's
  formatted-content export writes `*x*` (a real capture: `A paragraph with **bold**,
  *italic*, underline, ~~strike~~ and `` `inline code` `` marks.` — bold, strike and code
  agree, underline exports plain on both sides). Spelling-sensitive, every save of an italic
  document read back as a false `.conflict` (rules 0 and 1 miss, rule 2 sees a newer
  server), classic and native alike — and a resumed offline create recorded a false
  conflict in `migrateCreatedDocument`'s own rule-0 test. So the body rules, and that
  test, use `syncCanonicalMarkdown` (its emptiness is `canonicalMarkdown`'s): each
  `rendersInlineMarkdown` block's text becomes an encoding of `InlineMarkdown.parse`'s runs —
  exact text, marks as a sorted set (links by value), same-set neighbours joined. Only
  delimiter spelling, escapes and mark order drop out. **Never canonicalize by re-writing
  through `InlineMarkdownWriter`** (the first attempt): `normalized` moves whitespace out of
  bold/italic/strike, so `** a**` = ` **a**` and `2 * 3 * 4` = `2  _3_  4` — different runs,
  a missed conflict — and the writer returns nil for intraword/CJK `*x*`, disabling the
  compare for the whole block. **Everything else stays on strict `canonicalMarkdown`**:
  the native baseline (`EditorViewModel.nativeServerBaseline`) holds the server's raw
  markdown and a fresh fetch replaces it wholesale, so a spelling-only server change is
  installed as-is; and `ReplicaManifest.projectionDigest` is persisted (computed from
  `canonicalMarkdown`), so changing its form would strand stored native drafts. No saved
  byte moves — both save routes encode runs (`MarkdownYjs`). Pinned by `DraftSyncDecisionTests`
  (`testSyncCanonicalMarkdown…`, `testOurItalicPushReadBack…`),
  `NativeShadowExportParityTests.testTheRealCapturesMarksParagraphMatchesTheServerExport`
  (skips without `.review/`) and
  `DocumentSaveCoordinatorReplayMigrationTests.testAnItalicSpellingOnlyServerBodyIsNotADivergence`. The
  parser still misreads `***x***` (bold `*x` + `*`) and `**a *b***`; if the server spells
  bold+italic that way, that is a parser bug this does not cover.
- **Code spans and links bind tighter than emphasis.**
  `matchUnderscoreEmphasis`'s closing search steps over them whole, or `` _`_` ``
  closes on the `_` *inside* the code span and destroys it, and `_[x](a_ b)_`
  tears the link apart — both persisted by the full-overwrite save. `*`'s
  `matchDelimiter` does **not** step over them; leave it that way, because
  changing it moves the saved bytes of every `*italic*` and `**bold**` that
  already exists. When `_` and `*` fight over the same characters the leftmost
  opener wins, which is also what CommonMark does.
- **An underscore opener never reaches past an interior opener** (equivalently,
  a closer pairs with the nearest opener, as in CommonMark). The search stops at
  an interior lone `_` that can open but not close (a left word boundary),
  because that starts a *new* emphasis. So `_foo _bar_`
  italicizes only `bar` and leaves `_foo ` literal — the first-closer search
  reached past it and italicized `foo _bar`, disagreeing with the reading
  surface. It is not a full delimiter stack (deeper `_`+`*` tangles still differ,
  the out-of-scope soup class), but it never drops a character and only ever
  emphasizes less — the conservative direction.
- **Never let one run carry the same mark key twice.** `*_x_*` nests italic in
  italic; a BlockNote format map has one entry per key, so `adding(_:to:)` skips
  a mark already present (links exempt — nested links carry distinct `href`s).
  The golden hex tests cannot catch a duplicate: they hand-build their runs.
- **Differential-fuzz the scanner against itself before believing a byte claim.**
  Compile the committed `InlineMarkdown.swift` and the modified one into two
  standalone binaries, run both over one corpus, diff. The invariant that
  matters is *"no input lacking the character you changed may diverge"* — that
  is what proved the dedupe and the untouched `*` paths were behavior-preserving.
  Add Foundation as a third binary for an independent oracle. It earns its keep:
  it caught the code-span precedence bug above, on inputs no one would think to
  write.
- **Authoring a link is the only asymmetric inline edit.** The formatting bar's link
  button, and the text view's `nativeLink` edit-menu action, resolve the link at the
  caret through `NativeInputCoordinator.linkTarget()` — `NativeMarkSelection.linkRange`
  finds the run's `link` mark — into a `NativeLinkTarget`, then present `LinkEditorSheet`.
  Saving calls `applyLink(label:url:to:)`, which replaces the target range with the label
  text and applies the `link` mark; Remove calls `removeLink`, which applies a null link
  mark over the range. `sanitizedLinkURL` is the gate: an allowlist of
  `http`/`https`/`mailto`/`tel`, `https://` prepended when scheme-less, and
  **`(`, `)` and `\` rejected outright** — `matchLink` ends the destination at
  the first `)`, does not balance parens, and never unescapes it, so no
  parenthesised URL survives the round trip. An input that can't be made safe inserts
  nothing; the sheet stays open with the field marked. On the Mac the sheet opens with
  the address field focused (`DocsTextField(autoFocus:)`, deferred one run-loop turn as
  `SearchField` does) and Return runs the Save button's own action — `linkEditorCanSave`,
  so an empty or whitespace-only address saves nothing either way; that is the difference
  between the sheet working and having to click the field first. Touch keeps Return as the
  keyboard's own. On the Mac Escape cancels too (`.keyboardShortcut(.cancelAction)` on the
  Cancel button, as `SheetHeader` does).
- **A link to another document is just a markdown link.** The web editor stores
  one as a custom `interlinkingLinkInline` BlockNote node, but the server's
  markdown export flattens it to `[Title](<server origin>/docs/<uuid>/)` — the
  same link `documentShareURL` copies, and indistinguishable from a pasted URL.
  Nothing in the markdown marks it as internal, so a `.link` run in a `Text`
  used to reach SwiftUI's **default** `OpenURLAction` and leave the app for
  Safari. `readingSurface` therefore installs its own
  `.environment(\.openURL, …)`, and `documentLinkAction` (pure, in
  `Features/Editor/DocumentLink.swift`) classifies the tap: `.openInApp(id)`,
  `.alreadyOpen` (the document on screen — swallow it; `NavigationPath.append`
  does not de-duplicate, so a self-link would grow the stack), or
  `.openInBrowser`. The fallback is **`.systemAction`**, never `.handled`, so
  every external link behaves exactly as before. A URL matches only when its
  scheme is `http`/`https` (never `javascript:`/`data:`/`file:`), its `URL.host`
  equals `serverHost` **case-insensitively and exactly** — compare `host`, not
  the string: `https://docs.llun.dev@evil.com/…` is hosted at `evil.com`, and
  `docs.llun.dev.evil.com` must not pass as a suffix — and its `pathComponents`
  are exactly `["/", "docs", "<uuid>"]`, which folds the trailing slash away
  while rejecting `/docs/<uuid>/versions/1` and `/docs/new/`. The port is *not*
  compared (`serverHost` carries none). None of this is a fetch guard — the id
  only ever reaches the client's own `documents/{id}/` path — it stops the app
  from *intercepting* somebody else's link.
- `EditorViewModel.openLinkedDocument(_:)` resolves that id to the `Document`
  the view pushes, **reusing a `subpages` entry when the link names a listed
  sub-page**: it is the same value `SubpageRow` would push, it makes the common
  case instant, and it is the only way the link works offline. Otherwise it GETs
  `documents/{id}/` (`DocsAPIClient.document(documentID:)` — the DRF retrieve
  route; metadata only, no `content`). A failure is **deliberately not**
  `becomeUnavailable()`: a 404/403 there concerns the *linked* document and is
  no evidence about the one on screen, which would otherwise be torn down —
  along with any unsaved edit — over a dead link. `.sessionExpired` stays
  silent, because the shared client's `onSessionExpired` hook has already raised
  the re-login sheet.
- **Typing `[[` links a page; the native editor has three inline pickers, not one.** The
  slash menu opens on a *paragraph that starts with* `/` with the caret right after a
  whitespace-free "/query" (`slashQuery(text:kind:caret:)`, the native editor's rule;
  `slashMenuQuery` is recomputed from the caret on every selection change, so it closes
  when the caret moves out and never opens on its own; it filters on English titles, keywords
  and localized titles, and shares the inline pickers' hardware keyboard navigation — Up, Down,
  Return and Escape — through `NativeInputCoordinator` and `NativeTextView`); a choice
  (`applySlashItem`) removes only that token and keeps the text after it, inline
  markdown included, with the caret at its start (a Divider goes above kept text, Photo
  and File insert after it). The page picker opens wherever the caret sits right after
  `[[` plus a query (`nativeInlineTrigger(in:caret:slashSessionAnchor:activeMarks:)`,
  `Features/Editor/Native/NativeInlinePicker.swift` — pure, UTF-16, tested) in any
  editable inline block, respecting inline-object (`\u{FFFC}`), `code`/`link` marks and
  line-break barriers, and never while the slash menu is up; the slash menu's "Link page"
  item starts the same picker as a `.slashPageLink` session. The `@` mention picker is
  the third. It is **derived, not stored**: `NativeInputCoordinator.inlinePicker`
  recomputes from `activeInlineTrigger` and `inlinePickerSource`, so backspacing past the
  `[[`, typing `]`, moving the caret out of the query, a ranged selection, or leaving the
  block closes it with no state to unwind. The only stored state is an Escape dismissal
  keyed to that opener (`InlineTriggerKey`: block, kind, anchor; lapses once
  `hasInlineOpener` no longer finds the brackets) and the arrow-key highlight (reset by
  any new query). A query that has grown a space and matches nothing closes it too
  (`shouldAutoCloseInlinePicker`) — the user is typing literal brackets. Choosing a row
  (tap, Return, or a hardware Up/Down then Return — `NativeTextView.keyCommands` registers
  Escape whenever an inline picker source exists, and `handleInlinePickerKey(.escape)`
  dismisses the card only while it is up (otherwise Escape exits the editor); Up/Down are
  claimed only while the card also has rows (`claimsInlinePickerKey`), so caret movement
  is otherwise untouched, the empty state included) replaces `[[query` with a
  `NativeInlineObject.interlink` chip
  (`selectPageLink`), recording the title so it renders immediately. Return with nothing
  to pick still splits (`nativePickerReturn`). **Never during input-method composition**:
  while `compositionOwnsView` (the composition session is active, or the text view holds
  `markedTextRange`) the card is hidden and nothing can be picked — the commit would
  overwrite an inserted chip.
  **Candidates are this device's caches only, and only what this account is known to
  see** — neither metadata cache is cleared on sign-out and the children cache is per
  server but not account-scoped, so reading them wholesale would offer the previous user's
  titles (and write a dangling link into this account's document). So
  `EditorViewModel.nativePageLinkCandidates()` returns `subpages`; Home's cached lists
  (`DocumentCacheStore`, injected as `listCache`) only where a fetch for the signed-in
  account wrote them — each list carries a `fetchedFor` stamp, set by Home's and Shared's
  successful loads, cleared by a save without an account or a local insertion, read via
  `documents(fetchedFor:)`. A Home load captures the owner when it *starts*, so a load
  started before the signed-in id is known saves both lists unstamped; therefore
  `HomeViewModel.refreshSignedInUser()` runs `load()` whenever the id changes (`refresh()`
  and `reauthenticated()` then pay one redundant fetch), the cached children
  (`children(ofParents:)`) of those pages plus this document, and the signed-in account's
  downloaded offline library (`contentCache.offlineLibrary?.pages`), deduplicated so fresher
  subpages, list rows and cached children win over the library snapshot. No children list
  under any other parent is read, and nothing from another account's library or while signed
  out is ever offered. `cachedDocumentTitle(for:)` searches the same sources in the same order.
  It works offline and makes no request. The current
  document, pending creates (their id is re-keyed when the create syncs, so a link would
  dangle) and pending deletes are never offered. An **untitled** page has no words to match,
  so it is offered only while nothing is typed — where a page just created sits — and its row
  reads the localized "Untitled document" (`LocalizationStore.documentTitle(_:)`). Ranking
  (`rankedPageLinkCandidates`) folds case and diacritics, requires every query word, and
  orders title-prefix, word-prefix, then contains, newest first within each, six rows at most. The card
  (`NativeInlinePickerCard`, rendering `PageLinkPickerView` or `NativeMentionPickerView`)
  is the slash menu's glass sibling in the same `GlassEffectContainer`, hosted by
  `NativeInlinePickerHost` so a caret move re-renders only the card; VoiceOver hears
  "Link a page" when it opens and "No matching pages" when the query stops matching.
