# iOS design update — tab pages, dark mode, localization

> **Revised: 2026-12-11 — the Mac's Share sheet and outline are Mac controls.** On the Mac
> (Catalyst) only, the Share sheet drops its iOS sheet mechanics: a member's role and the link
> access are SwiftUI `Menu` pull-downs on their own control instead of `.confirmationDialog`
> action sheets, with the same choices and the same view-model actions (`shareRoleChoices`,
> `shareLinkReachChoices`); the link access is one bordered `surfaceSunken` row holding the reach,
> its hint and the chevron (`ShareLinkAccessRow`) — iPhone and iPad wear the same row, where it
> opens the dialog — so the control reads the same on every platform; someone who may not change link access sees it as plain text; under a link that is not
> restricted, a second bordered row says what people with the link can do (`shareLinkRoleChoices`:
> Read or Edit, with Comment only while it is the link's own role) and opens the same way; a typed
> address nobody matches is offered as "Invite …", which asks for the role and sends an email
> invitation (`ShareViewModel.emailToInvite`); Copy link is a `medium`, non-full-width, non-pill `DocsButton`; and the
> sheet is a fixed `440×600pt` (so the scrolling member list is never clipped) and has no drag
> indicator. Command-F and "In this document" open the outline as a `320×440pt` `.popover` anchored
> at the editor's top-trailing corner, under the toolbar's trailing buttons, instead of a sheet over
> the page; Escape closes it. The iPad opens the same popover, since a
> sheet there is a centred form that covers the match being stepped to; a narrow iPad window turns it
> into the half-height sheet. iPhone and iPad keep the confirmation dialogs and the full-width Copy
> link, and the iPhone keeps the outline sheet. On every platform Remove asks first in an alert,
> which warns when the row is the reader's own, and the controls wait with a spinner in the header
> while a change is on its way. Implementation:
> `ShareSheetView.swift` (`ShareSheetChrome`, `ShareSheetPresentation`), `ShareMemberRow.swift`,
> `DocumentOutlineSheet.swift` (`DocumentOutlineLayout`, `OutlinePresentation`).

> **Revised: 2026-11-03 — The large title stays drawn when the offline banner arrives.** Inserted
> while Home was already up (after a pull to refresh, once the debounced banner showed), the banner
> pushed the list's scroll view down and the bar stopped drawing the large title and subtitle. On
> Home, Shared and Search the banner is now a top safe-area inset of the scroll view instead of a
> sibling above it. Collapsed, it still sits flush under the bar. No colour, spacing or string change.

> **Revised: 2026-11-01 — The offline banner no longer covers the large title.** `OfflineBanner`
> filled itself with the bare `.background(gray050)`, the ShapeStyle overload that ignores the safe
> area on every edge; set right against the navigation bar, the fill reached up through the whole
> bar and painted over Home's large title and subtitle (and Search's and Shared's). The fill is now
> kept from bleeding through the top edge (`ignoresSafeAreaEdges: .horizontal`, so it and its
> hairline still run edge to edge in landscape).
> No colour, spacing or string change.

> **Revised: 2026-11-01 — Continue reading also restores a document opened from its cache.**
> A document whose body was already on the device reopened at the top: its cached body is
> installed by `load()` after the reading surface has appeared over an empty page, so the restore
> was decided and scrolled in the same update that inserted the rows, before any was laid out,
> and the scroll had nothing to reach. Only a body fetched from the network (which arrives behind
> the loading placeholder and brings a fresh surface) restored. `ReadingPositionSession` now
> decides (`beginRestore`) and scrolls (`takeRestoreScroll`) separately: the scroll waits for the
> target row to report a laid-out frame (`readingRestoreScrollStep`), and the Back to top pill
> appears at that moment, when the reader lands. A finger on the page, an outline jump, switching
> to editing or leaving drops a restore that has not landed yet; nothing is saved while one is
> waiting; a target row that is not shown (a completed item under "Hide completed", even when
> that leaves no rows at all) is dropped at once, judged against the rows the surface presents
> rather than the ones that have reported a frame, so the restore never waits for a frame that
> is not coming; changing "Hide completed" also drops a pending restore. No visual, motion or string change: the scroll
> is still instant, Reduce Motion and the VoiceOver announcement and pill behave as before.

> **Revised: 2026-11-01 — Editor micro-motion (Direction D3).** Four small pieces of motion in the
> editor, all with their rules in `DocsMotion+Editor.swift` (pure functions of Reduce Motion,
> unit-tested) and all built on `DocsMotion.crossfade`. **Checklist:** ticking or unticking a
> checkbox fires a selection haptic (`.sensoryFeedback` triggered by the person's own tap count,
> so the first render and a collaborator's edit arriving over sync stay silent) and swells the
> glyph 1.18x with a short overshoot (`scaleEffect`, so layout is untouched). The native editor's
> checkbox is a `UIButton`: it does the same in its own action, with `UISelectionFeedbackGenerator`
> and `DocsMotion.checklistPulseLayerAnimation()`. With "Hide
> completed" on, a tick is two phases (`ChecklistSettling`): the row first stays on screen,
> checked, while the glyph pulses, then after `checklistSettleDelay` (0.3s; 0.15s under Reduce
> Motion) it leaves with a cut, as with a remote edit or the Hide completed switch: the row leaves
> the text storage, and the words at the top of the screen stay there. Unticking during the beat keeps the row; a peer removing or unticking it, the
> switch, or leaving the screen ends the beat. **Save status:** "Saving…", "Saved" and the other states crossfade with a
> slight blur inside a `ZStack` in the slot the indicator already reserves (every state keeps its
> `rowMinHeight` floor, so nothing around it moves); the "Saved" check is a stroked shape that
> draws itself in; the animation is an ease, never a spring, because it runs on every autosave.
> **Formatting bar:** the shipped `NativeFormattingBar` never swaps its row, so the
> `formattingBarSwitch…` motion tokens have nothing to animate. **Presence:**
> `AvatarGroup` overlaps its discs by 0.1 of a diameter, which leaves the initials clear, and takes optional per-face `identities` (the collaborator's client id) and an
> `arrivalTransition`, so a newly joined avatar springs in (scale from 0.4 with opacity) while the
> others stay put; the disc colour is unchanged. **Reduce Motion:** no scale, slide, spring or
> blur — each piece is a plain opacity crossfade (the check is simply drawn); **haptics stay on**,
> since they are not motion. VoiceOver is unaffected: no label, trait or order changed, and the
> new check shape is hidden like the glyph it replaces.

> **Revised: 2026-11-01 — the Pages drawer follows your finger (Direction D2).** The drawer is no
> longer a transition that plays on a bool: `PagesDrawerPresentation` (a modifier on the editor)
> holds a `progress` from 0 to 1, and the panel's offset (`pagesDrawerPanelOffset`) and the scrim's
> opacity (`pagesDrawerScrimOpacity`, the scrim token scaled from 0 to its full strength) both read
> it, so the same view serves the toolbar button, a scrim tap and a finger. A pull from the leading
> edge mounts the drawer and tracks the finger 1:1 (`pagesDrawerProgress`); past fully open the
> panel stretches by an asymptotic rubber band (`pagesDrawerRubberBand`, never more than 32pt, and
> the panel's background reaches that far past its leading edge and under the top and bottom safe
> areas, so no gap shows). On release `pagesDrawerSettle` adds the flick's momentum
> (`swipeFlickProjection`, the same fast deceleration the swipe rows use) to the position and opens
> at or past half; the panel then springs (`PagesDrawerMotion.settle`, 0.4s with a 0.15 bounce),
> starting at the finger's release speed (`DocsMotion.normalizedSpringVelocity`, as the swipe rows
> do). A drag cannot take hold of the panel while it springs
> (`pagesDrawerMayBeginDrag`): its model position is then the spring's target, so the panel would
> jump before following the finger. Dragging the open drawer left — on the scrim or the header's
> title area — closes it by the same maths; a tap on the scrim still closes it. The list rows are
> left out of the close drag on purpose: their own leftward swipe reveals Move and Delete, and two
> recognizers on one drag would do both. So is every `Button` — the header's close button and the
> Add a subpage footer — because a `Button` can still fire on touch-up after a pan, and a close
> drag begun on that footer would create a page. What a release writes and announces, an outside change
> winning over a drag in flight, and when the drawer view unmounts are pure functions
> (`pagesDrawerFinish`, `pagesDrawerPresentationStep`, `pagesDrawerShouldUnmount`) that the modifier
> only applies. **Reduce Motion:** the panel still follows the finger (direct manipulation, not
> motion), but the release settles with no animation (`DocsMotion.animation`), so there is no
> overshoot. **VoiceOver:** the toolbar button is unchanged and remains the only path a screen
> reader needs; a drag that opens the drawer posts the same screen-changed announcement the button
> does; the panel is modal (`isModal`), so VoiceOver stays inside it while it covers the page, and
> its escape gesture closes it as Escape and the close button do. **System swipes at the edge:** the editor is pushed in a `NavigationStack` on iPhone, where
> the left edge already means "back", and on iPad a split view with its sidebar hidden shows the
> sidebar with a swipe from the same edge. The drawer's recognizer
> (`PagesDrawerPanGestureRecognizer`) therefore only starts a touch in a 36pt strip that is inset
> 24pt from the edge when either system swipe is possible — the hosting `UINavigationController` can
> pop (`pagesDrawerCanInteractivePop`: more than one controller and the pop recognizer enabled), or
> the hosting `UISplitViewController` is expanded, offers `presentsWithGesture` and has its primary
> column hidden (`pagesDrawerCanRevealSidebar`) — so a swipe from the very edge still goes back or
> shows the sidebar. Where neither applies — the iPad detail pane beside a visible sidebar — the
> strip starts at the edge itself. Inside the strip the navigation controller's back swipes
> (`interactivePopGestureRecognizer` and iOS 26's `interactiveContentPopGestureRecognizer`, matched
> by identity) wait for the drawer's to fail (`shouldBeRequiredToFailBy`), which is what lets the
> content back swipe and the drawer pull share that part of the screen; a touch outside the strip
> fails the drawer's recognizer on the spot, releasing them immediately. Like the swipe rows, the
> recognizer refuses a vertical or wrong-way drag outright rather than ignoring it
> (`swipeGestureLatchDecision`), so scrolling is untouched, and it runs alongside only a scroll
> view's own pan, so text selection keeps exclusive ownership of a touch it has claimed. The gesture
> is off while anything else is presented or asking to be, and mirrors in right-to-left layouts. The
> maths and the presentation decisions are unit-tested in `PagesDrawerPanTests`; the feel constants
> (`PagesDrawerMetrics`) want tuning on a device.

> **Revised: 2026-11-01 — Search finds documents on the device first (Direction B).** As the
> user types, Search shows matches from the documents already cached on the device at once (no
> debounce), then merges the server's rows when they arrive: a document both found appears once
> in the server's position, and the device's matches the server did not return follow under an
> "ON THIS DEVICE" section label (the existing `sectionLabel` style, no new token). Results on
> screen stay while a refined query loads — the server's section keeps the previous answer's
> rows until the new one lands, with the device's new matches deduped against them, so the list
> does not collapse and re-expand per keystroke; those rows are kept only while the query
> refines theirs (not for a recent term, a deleted character or another word typed offline
> before a reconnect) and a failed request drops them. The skeleton shows when there is nothing
> from the device or the server yet, offline too until the device has answered, so the empty
> state never flashes before the device's rows. A new query clears the previous one's error
> (offline too). Rows found for one account are never shown to another after a re-login; the
> server's rows and Quick access belong to the sign-in session that fetched them, so an answer
> landing before the re-login has learned the account is kept, and the device is searched again
> once it is known. Offline, Search
> stays usable: the `OfflineBanner` reads "Results from this device only", the search field is
> enabled (Home's compact shortcut too), the server's retained rows are ignored and Quick access
> is hidden. Matching reuses
> `searchHighlightRanges`' rule (case- and diacritic-insensitive, substring, every term must
> match) over title, excerpt and cached body text, ranked title matches first and then recency;
> a body-only match shows the matching line as the row's excerpt so the highlight is visible.
> Only lists stamped for the signed-in account are read. Two new strings
> (`search_offline_local_only`, `search_on_this_device`) in all 11 languages; no new colour,
> spacing or motion.

> **Revised: 2026-11-01 — Documents reopen where you left off reading.** Leaving a
> document (the screen disappears, or the app moves to the background) records the
> block at the top of the screen; reopening scrolls the reading surface straight to it
> once the content is there, so a long document no longer starts from the top every
> time. A small glass **Back to top** pill (`BackToTopPill`, text only, 44pt minimum
> height, Dynamic Type via `DocsFont.footnote`) floats near the bottom edge for about
> six seconds after such a restore and goes away on its own, on the first scroll, or
> when tapped (which scrolls to the top). With VoiceOver running the restore is announced
> ("Continued where you left off", `editor.continued_reading`), the pill does not time out
> (it stays until a scroll, a tap or leaving), and "Back to top" is also an accessibility
> action on the reading surface. Nothing is restored when the saved block is
> within the first two blocks (the first screenful already shows it, and being back
> there clears the saved position), when the block can no longer be found, or once the
> reader has started scrolling before the content arrived. The restore is instant, never
> animated; with Reduce Motion the pill also appears and goes without animation and the
> scroll to the top is instant. The position is a block id plus a short hash of the
> block's normalised text (block ids change on every parse, so the hash is what survives
> a relaunch or an edit made elsewhere), keyed by server origin and document id, capped
> at 200 documents (least recently read first) and cleared on sign-out. No new colour or
> spacing token. Implementation: `Schrift/Features/Editor/ReadingPositionStore.swift`
> (pure store, fingerprint and restore rules), `ReadingPositionSession.swift`,
> `BackToTopPill.swift`; strings `editor.back_to_top` / `editor.back_to_top_a11y`.
> Jumping from the "In this document" outline (a heading, a find match or the title) is
> the reader choosing where to be: it ends the pill at once and settles the restore, so
> content arriving later cannot pull the page back; where the jump lands is what is
> remembered on leaving.

> **Revised: 2026-11-01 — Tactile polish: swipe haptics, shimmering skeletons, Reduce Motion
> coverage (Direction D4).** `SwipeRevealRow` fires a light impact (`.sensoryFeedback`) each
> time a live drag crosses the open threshold (the point `swipeRevealSettle` opens at), and
> again each time it crosses back; `swipeRevealThresholdUpdate` is the pure decision, with a
> 6pt re-arm band (`SwipeRevealMetrics.thresholdHysteresis`) so a finger on the line does not
> stutter, and a drag that starts on an already-open row begins past the threshold so grabbing
> it is silent. Haptics are not motion, so Reduce Motion does not gate them. `Skeleton` swaps
> its opacity blink for a shimmer: a highlight band (`surfacePage` at 70% in light, `textPrimary`
> at 10% in dark — theme tokens only) sweeping across the bar every 1.6s. A private `ShimmerBand`
> owns the sweep phase and runs one `.linear` repeating animation of it, attached to the band for
> `phase` alone, so SwiftUI steps only the `GeometryEffect` each frame and the view body is not
> re-evaluated per frame (bars in a `SkeletonList` appear together, so they sweep in step). The band's position comes
> from its live size through a `GeometryEffect` (`skeletonShimmerBandTransform`), so the bar's frame
> never joins the repeat and a bar that resizes is still crossed edge to edge; the phase resets to 0
> on disappear so a reappearing or reused bar sweeps again. Under Reduce Motion there is no shimmer view at all and
> the bars are static (`skeletonShimmerIsEnabled`). New `DocsMotion` maps Reduce Motion to
> animations: `animation(_:reduceMotion:)` is `nil` (instant) when reduced, and the toast —
> the one animation outside the editor that lacked a fallback — slides up normally but only
> crossfades (`DocsMotion.crossfade`) under Reduce Motion. Home, Shared and the swipe row's
> settle already gated their `.snappy` list/banner animations; the swipe row now goes through
> `DocsMotion`. The Pages drawer is covered separately (D2, above).

> **Revised: 2026-11-01 — outline and other sheets.** The outline keeps the canvas interactive, so
> a second sheet cannot be stacked on it. Every other presentation the editor owns — Share and
> Options, the Pages drawer, the link editor (formatting bar or a link's Edit), the photo and file
> pickers (formatting bar or slash menu), a sub-page's Move and Delete, the undo and conflict
> prompts, an attachment card's QuickLook preview — is held while the outline is on screen:
> asking for one closes the outline, and it presents once the outline has finished dismissing
> (`OutlinePresentationGate`; attachment cards in the editor hand their preview up through
> `AttachmentPreviewAction` and still present it themselves elsewhere). Leaving for another
> document (a page chip, a Subpages row, Add a page, the drawer) is held the same way, so the
> outline never stays open over the next document (`OutlineHeldNavigation`). Nothing is
> disabled and no request or typed text is dropped; Command-F is off while something else is up.
>
> **Revised: 2026-11-01 — "In this document": an outline with find.** The editor gains
> a sheet for the document that is open, separate from the Pages drawer (which is about
> the *other* pages). It opens from a new first row in the Options sheet (the `subject`
> glyph, "In this document") and, with a hardware keyboard, from Command-F, which also
> puts the caret in the find field. Detents `.medium` and `.large` with the drag
> indicator, a `SheetHeader`, and a flat, boxless list on `surfacePage`. Top to bottom: a
> `SearchField` ("Find in this document"); while it has text, one line with "2 of 5"
> (`footnote`, `textSecondary`) and previous/next `IconButton`s that wrap around; then the
> document title (a way back to the top) and the level 1-3 headings, each indented one
> gutter per level and 44pt tall at minimum — `headline` for level 1, `body` for level 2,
> `subhead` in `textSecondary` for level 3. A heading whose section holds matches turns
> `textBrand` and gains an accent `Badge` with the count (the heading itself and its
> sub-headings included). Tapping a heading scrolls the canvas on screen — reading or
> editing — to that block and closes the sheet; stepping through matches scrolls without
> closing, and background interaction is enabled at the half-height detent so the text stays
> visible and scrollable above the sheet on iPhone (the iPad and the Mac show a popover instead,
> above). Stepping and a new query
> announce "N of M" to VoiceOver; while reading with completed checklist items hidden, find
> covers only the blocks drawn; in editing, tapping a heading leaves the caret where it was. Matching is case- and
> diacritic-insensitive over the text a reader sees (inline markdown stripped), counted
> per occurrence (a card stays one match). No new colour or icon; no animation, so nothing to gate on Reduce Motion.
> Options and the Mac "…" menu also carry **Find in this document**, which opens the same sheet with
> its field focused. **A search result opens at its match**: a page opened from a search scrolls to
> the first match of that query and shows `DocumentFindBar` at the bottom, one glass capsule with
> the query, "2 of 5", the same previous/next buttons and a close. Closing, or starting to edit,
> clears the match and leaves the page where it is. A page with no match in its text (only its title
> matched) opens at the top with no bar, and looks again for ten seconds as newer text lands from the
> server, unless the reader has scrolled away.
> Every match in view is tinted over the text and the current match is marked stronger with an outline. Implementation:
> `Schrift/Features/Editor/DocumentOutline.swift` and `DocumentOutlineSheet.swift`.

> **Revised: 2026-11-03 — Documents slide open again; the zoom below is withdrawn.** Popping the
> zoom transition on iOS 26 intermittently left the navigation bar in its collapsed large-title
> state, so Home's "Schrift" title and server subtitle were missing on return (a blank band under
> "+", or an inline title until the list was dragged). App-side repairs (scrolling to top, toggling
> the title display mode, a new scroll view identity, a different editor title mode) did not hold,
> while the standard push never showed it, so every editor push now uses the system slide and
> `DocumentZoom.swift` is gone. The note below is kept as history.

> **Revised: 2026-11-01 — Documents zoom open from their row (Direction D, Tactile).** On a
> compact-width stack, opening a document from Home (a row or a pinned card), Search results or
> Shared uses the iOS 18+ zoom transition: each row is a `matchedTransitionSource` and the
> pushed editor applies `.navigationTransition(.zoom(sourceID:in:))` at the
> `navigationDestination` site in `MainTabView` (nothing under `Features/Editor/` changed).
> The source is clipped to `DocsRadius.lg` over the surface it is drawn on (`surfacePage` for a
> row, `brandFillSubtle` for a `PinnedCard`) so the grow starts seamlessly
> (`DocumentZoomSourceStyle`). The namespace travels in the environment
> (`documentZoomNamespace`, one per stack, nil — so no source — in the iPad split view, which
> selects rather than pushes); a source id is the document id plus its list (`DocumentZoomSurface`),
> so Home's list under a pushed Search screen never registers a duplicate. A push that is not from
> a row (page chips and "new page" in the editor, a created document) has no source and uses the
> default push. The source travels on the path element itself: the stacks push a `DocumentPush`
> (the `DocumentEditorRoute` plus an optional `DocumentZoomSourceID`) built by `documentPush`, and
> the `navigationDestination(for: DocumentPush.self)` receives both, so nothing parallel to the path
> has to be kept in step with it. Reduce Motion is decided once at push time: with it on the push
> records no source and gets the default transition; the destination reads only the stored value, so
> toggling Reduce Motion never rebuilds an open editor and the next push picks the new setting up.

> **Revised: 2026-11-01 — Search shows skeleton rows and highlights what matched (Direction A).**
> While a query is in flight and there are no results yet, Search draws a `SkeletonList`
> (`.ledger` shape, the same rows as the results) instead of a spinner, honouring Reduce Motion
> as `Skeleton` already does; results already on screen stay while a refined query loads
> (`searchShowsSkeleton`). Result rows take `DocRow(highlightQuery:)` (nil by default, so Home
> and every other list are unchanged): the matched words in the title and excerpt are drawn on
> `accentTint` in `textPrimary` and semibold. `accentTint` is a soft tint of the theme's accent
> (White keeps `brandFillSubtle`, which is the page's own colour in all but name on Mist and
> Paper), and the formatting bar's active buttons wear it too. Matching is `searchHighlightRanges(in:query:locale:)`
> — whitespace-tokenised (at most 8 distinct terms), case- and diacritic-insensitive with the
> app locale, substring based so CJK works, overlapping or touching ranges merged. When the first
> match starts beyond ~12 characters (per excerpt line; independent of Dynamic Type and script
> width), `searchExcerptWindow` starts the excerpt on a word about that far before it with a
> leading "…" (skipping ahead to the next word is only done when at least half the context remains before
> the match; otherwise a cut word that begins the excerpt leaves it unchanged). Pending-delete rows are never highlighted (`docRowHighlightQuery`), keeping their
> dimmed strikethrough uniform. VoiceOver is unchanged: the row label
> is composed from plain text and never carries the highlight. No new colour token or string.

> **Revised: 2026-11-01 — Typing `[[` links a page.** In edit mode, `[[` opens a
> floating **"Link a page"** card above the keyboard — the slash menu's sibling: the same
> `.glassEffect(.regular)` surface in the same `GlassEffectContainer` as the formatting
> bar, `DocsRadius.lg` corners, and the same four-row `@ScaledMetric` height cap. A
> `caption` heading in `textTertiary`, then up to six documents matching what was typed
> after `[[` (case- and diacritic-insensitive), each a `description` glyph on a
> `brandFillSubtle` tile in `textBrand`, the title in `body` `textPrimary` with the
> matched part bold. The row Return picks has a `brandFillSubtle` fill (`DocsRadius.md`);
> hardware Up/Down move it. No match shows "No matching pages" in `textSecondary`. An untitled
> page — every page a fresh create makes — is listed with the localized "Untitled document"
> rather than dropped: it has no words to match, so it appears while nothing is typed.
> Choosing a row inserts an ordinary page chip (`[Title](https://<host>/docs/<uuid>/)`).
> No new token, so it follows every theme and both modes; it lists only documents
> already cached on the device that the signed-in account is known to see, so it works
> offline. It stays hidden while an input method is composing, and with no matches Up and
> Down keep moving the caret. Behaviour and rules: the `[[`
> bullet in [`standards/editor-save.md`](standards/editor-save.md) and `Schrift/Features/Editor/PageLinkPicker.swift`.
>

> **Revised: 2026-11-01 — Ledger rows on Home and Search (Direction A).** A document row
> now has a tile, a title that may use two lines, one line of the document's text and a
> sub-page count. `DocRow` takes an optional `excerpt` (`footnote`, `textSecondary`, one line,
> whitespace collapsed by `docRowExcerptText`) and `pageCount` (`Document.numchild`; a
> `surfaceMuted` capsule "4 pages" trailing the excerpt line, plural-aware through the
> `docrow.pages.*` keys including the Slovene dual/few forms). The date stays trailing on the
> title's first line, except in the iPad sidebar, where the title has the full width and one
> line under it holds the link access icon, the date and the page count ("3d ago · 4 pages", `docRowSidebarDetail`); the
> document's text shows there only for a search match. The title's line limit is 2 when a second line exists
> (`docRowTitleLineLimit`), and 2 in the sidebar whether or not the row has one of its own — its
> column has the room, and one line there is truncation rather than restraint (`SharedRow` takes
> the same) — and the accessibility-size layout stacks (excerpt up to two
> lines, then the link access icon and date, then the badge). The composed VoiceOver label reads
> title, pinned, state/reach, date, page count, excerpt — the excerpt is spoken last and capped
> to about 100 characters at a word boundary with an ellipsis (`docRowSpokenExcerpt`), so a long
> excerpt does not bury the row's state. The tile: a title that *starts with an emoji*
> shows it as the tile and displays the title without it (`docTitleParts`; digits and `#`
> are not emoji, an emoji-only title is left whole), and a blank remainder — empty **or
> whitespace-only**, which is how a new page is created — reads as the localized "Untitled
> document" (`docRowTitleParts` over `LocalizationStore.documentTitle(_:)`, so Home, Shared,
> Search and the Mac sidebar's subpage rows agree). Every smaller list of pages splits the same
> way rather than printing the emoji twice: `SubpageRow`, the pages drawer's root and tree rows,
> the `[[` page link picker's leading tile, and the Move sheet's rows (an
> emoji in the icon column, sized from it as `ListRow`'s `emoji` is, and hidden from VoiceOver — the row's title
> carries the identity there, as everywhere); otherwise the page glyph sits on a soft
> tint (the accent at 16%) picked by hashing the document id into the Avatar palette
> (`docTileTint`) — stable across launches and renames. No new colour token. `DocRow(selected:)`
> marks the document open beside the iPad sidebar with `sidebarSelection` at `DocsRadius.md` and
> the selected trait, as the pages drawer marks the open page's row — that one takes
> `accentTint` with the accent title, since the drawer is drawn on `surfacePage`; the sidebar
> row is drawn on the sidebar's own `surfaceSunken`, where `brandFillSubtle` is that same colour on
> Mist and Paper. Its date takes
> `sidebarSelectionDateInk` instead of `textTertiary`, which is under 4.5:1 on that fill on White and in light mode. **Pinned** is a
> horizontal shelf of `PinnedCard`s (168pt wide, scaled with Dynamic Type; `brandFillSubtle`
> surface, `DocsRadius.lg`, title ≤ 2 lines, excerpt ≤ 2 lines) on the compact/page canvas
> only; the iPad sidebar (`DocsCanvasRole.sidebar`) and accessibility text sizes keep vertical
> rows (`pinnedShelfIsEnabled`). A card's swipe actions are its context menu and VoiceOver
> actions — and so are a row's: `SwipeRevealRow` attaches that same menu on every platform
> (right-click on the Mac, long-press on iPhone and iPad), so the rows below the shelf are not
> the only place an action takes two gestures to find. One modifier draws that menu everywhere
> (`swipeActionsContextMenu`), and each of its rows carries the action's own glyph as a `Label`
> icon — a `UIMenu` on the Mac draws images, so it is a template image
> (`MaterialIcon.templateImage(pointSize:)`, 22pt as the editor's menus use), never a `Text`
> glyph. **Copy link and Duplicate are in the menu only** (`documentRowPageActions`, `isMenuOnly`): a
> swipe strip has no room for them. Duplicate asks about subpages, says "Duplicating…" and opens the
> copy, as Options does, and goes while offline. **Shared and Search rows carry that
> same menu too** — Pin/Unpin, Copy link, Duplicate, Move and Delete from `documentRowSwipeActions`, so a document
> offers the same verbs wherever it is listed — and the Shared tab's Mac-sidebar subpages get
> it through `SidebarSubpages(menuActions:)`, as Home's do. What a read-only row keeps is Pin:
> `move` and `destroy` are the abilities that decide those two, and a reader holds neither. `SkeletonRow(shape: .ledger)` has the same shape (tile, title with trailing date,
> excerpt line) and the same padding, so loading → content does not shift; Shared's
> placeholder uses `SkeletonRow(shape: .shared)` (compact two-line, same tile box and the row's
> own 12pt inset, so its tile starts where the loaded row's does). Skeleton
> bar and line heights scale with Dynamic Type. `PinnedCard` also sets a rounded
> `.contextMenuPreview` content shape. `SharedRow(selected:)` marks the open document in the
> iPad sidebar's Shared source with `sidebarSelection` too, and its subtitle — which carries the
> row's date at its **end** — takes `sidebarSelectionDateInk` on that row and wraps to two lines
> everywhere, since one line cut the date off first; the sidebar's Documents and Shared
> source rows (`MacSidebarSources`) take `sidebarSelection` when chosen.
> **The Mac sidebar's document rows are compact one-line rows** (`MacSidebarDocRow` inside
> `MacSidebarRow`; `macSidebarRowMetrics` decides, so iPhone and iPad keep `DocRow`/`SharedRow`):
> 32pt high, a 16pt disclosure slot, a 20pt icon with no tinted tile, the title in `subhead`
> (15pt, medium when selected) on one line with tail truncation, and the relative date trailing
> in `caption` — `textTertiary`, or `sidebarSelectionDateInk` on the selected row. The page-count pill, the second line and the pin badge are gone
> (the count stays in the VoiceOver label). The selected row is `sidebarSelection` with the fill
> wrapping the disclosure slot, and a row under the pointer takes `surfaceMuted` (`macHover`).
> `sidebarSelection` is a token of its own because `brandFillSoft` — and `brandFillSubtle`, which the
> source rows used — is exactly `surfaceSunken` on Mist and Paper, so the selection was invisible
> there; each theme's value keeps a ≥1.2:1 step off the sidebar and stays distinct from the hover
> fill (`MacSidebarRowTests`). A 1pt `borderDefault` hairline runs down the sidebar's trailing
> edge.
> On the Mac, a Documents or Shared row with subpages gets a chevron before it, and expanding it
> lists its subpages beneath it to any depth (`SidebarDisclosure`, `SidebarSubpages`): the same
> one-line rows, indented 14pt per level, the open one filled like the rows above. A row without
> subpages keeps the 16pt slot, so every icon at one level lines up. Levels
> load through `PagesTreeViewModel` (the Pages drawer's model, with a root that names no document),
> so they are cache-first, follow deletes and moves, and are refetched when the open document
> changes or a change the lists cannot see lands (`followLandedSaves`). Right-click on a Documents row or one of its subpages offers Add a subpage, Move and
> Delete (Pin and Unpin too on a Documents row); Shared rows and their subpages expand but have no
> menu.

> **Revised: 2026-11-01 — The theme picker previews each theme as a small document.** The
> "Aa" swatch per theme is replaced by a specimen drawn through that theme's own
> `DocsColors` in the current light/dark appearance: a bold sample title, two placeholder
> lines (`textPrimary` at 35%) and a page chip that mirrors `DocumentLinkChip`
> (`brandFillSubtle` background, `textBrand` title, `description` glyph). The selected theme
> keeps its check and gains a 2pt `brandFill` border. The specimen is decorative
> (`accessibilityHidden`); each option stays one button with name, description and the
> selected trait. At accessibility Dynamic Type sizes the specimen stacks above the name
> (`rowUsesStackedLayout`) and fills the row width there, since its scaled fixed width would
> overflow a phone at AX4/AX5 (`themeSpecimenFixedWidth`). No colour values or typography tokens changed; the paired
> `ThemeSwatch` remains for the design-system catalogue.

> **Revised: 2026-11-01 — Shared rows lead with the sharer's face.** A Shared row now
> leads with the sharer's `Avatar` (38pt, the same box as the tinted `DocIcon`) instead of
> the generic document icon; the trailing `AvatarGroup` stays but no longer repeats the
> sharer (`sharedRowFaces`). Until the accesses call lands, or when it fails or the device
> is offline, the row keeps the `DocIcon` in the same slot, so height and text origin
> never change and the row is never an empty circle. Subtitle and VoiceOver label
> conventions are unchanged (the subtitle names the sharer). Implementation:
> `Schrift/Features/Shared/SharedRow.swift`, `SharedRowData.swift`.

> **Revised: 2026-10-17 — Links to other documents are page chips.** A markdown link
> to another document on the user's server (`[Title](https://<host>/docs/<uuid>/)`, the
> links `documentLinkAction` opens in the app) is drawn as a **page chip** on both the
> reading and editing surfaces: a rounded `brandFillSubtle` background
> (`DocsRadius.md`), `textBrand` title, **no underline**, and the `description` (page)
> glyph before the title — inline in a sentence or alone on its line. External links
> keep the underlined brand style. No new token: `textBrand` on `brandFillSubtle` is a
> pinned contrast pair in every theme and mode. The icon, padding and slot scale with
> the block's font (`DocumentLinkChipMetrics`, in whole points), so with Dynamic Type, and
> both surfaces reserve exactly the same icon width so tapping into edit mode never
> re-wraps a line. Display only — the saved markdown is unchanged. Implementation and
> accepted residuals: `Schrift/Features/Editor/DocumentLinkChip.swift` and the
> page-chip bullet in [`standards/editor-save.md`](standards/editor-save.md).

> **Revised: 2026-10-09 — One text-style button, and a fade where the bar scrolls.**
> *Superseded: `NativeFormattingBar` has separate mark buttons and no long press (see the
> circular icon controls note below).*
> Bold, italic and link share one formatting-bar button on the list/quote terms: a tap
> applies the remembered default (bold at first; local preference
> `schrift.editor.defaultTextStyle`), a long press swaps the row for Close, Bold,
> Italic and Link, the default in the brand colour. The whole family is disabled where
> inline markdown isn't rendered (code blocks, images, attachments). The bar is now add,
> text style, list, quote/code, attach — five buttons, seven on a list item (Outdent
> and Indent). The buttons are 44pt and don't grow with Dynamic Type. The five-button
> row (240pt) fits every supported iPhone column, even under Display Zoom. The
> seven-button list-item row (332pt) fits the standard 343pt-or-wider column but
> overflows narrower ones: a screen Display Zoom narrows to 320pt (leaving a 288pt
> column) and narrow iPad containers (Slide Over, a ⅓ split). There the row
> scrolls horizontally and a ~24pt fade marks the edge with hidden buttons.
>
> **Revised: 2026-10-08 — One Attach button in the formatting bar.** *Superseded in
> part: Attach is now a menu, not a row swap.* The bar's last
> slot is now **Attach** (`attach_file`, U+E226, bringing the bundled subset to 80
> icons). A tap swaps the row in place for Close, **Photo** (`image`) and **File**
> (`description`) — the same swap the list and quote families use on a long press —
> so any file, a zip included, can be attached from the bar and not only from the
> slash menu. The row keeps its width; File is disabled offline and on a document the
> server hasn't seen, since it uploads at once.

> **Revised: 2026-10-08 — Nested list items, and how to re-subset the icon font.**
> Bullet, numbered and checklist items can nest (Tab / Shift-Tab, or the formatting
> bar's **Outdent** and **Indent** buttons). Each level is inset
> by `EditorBlockMetrics.listIndentStep` (`DocsSpacing.spaceMD`, 24pt — roughly an
> adornment and its gap, so a child's marker sits under its parent's text). Both
> surfaces apply the inset through `listIndentInset(_:)`, always (zero at the top
> level), so indenting never changes a row's structure and never recreates the text
> view. Numbering restarts at 1 for each level and continues across a sub-list.
>
> The two new glyphs are `format_indent_increase` (U+E23E) and
> `format_indent_decrease` (U+E23D), bringing the bundled subset to 79 icons. To
> add a glyph, re-subset from the upstream variable font
> (`MaterialSymbolsOutlined[FILL,GRAD,opsz,wght].ttf`, the version the existing
> subset was cut from) with fontTools: **subset first** to every codepoint in
> `MaterialIcon`, **then** instance the axes to
> `GRAD=0, opsz=24, wght=400` keeping `FILL` variable (instancing first fails on
> `.notdef`), drop the `prep` table, and before committing compare the existing
> glyphs' outlines and `gvar` deltas against the old file — they must be identical.
> `MaterialIconTests.testBundledFontHasAGlyphForEveryIcon` fails for any icon the
> font lacks.

> **Revised: 2026-10-05 — Quiet, Unboxed personal themes.** White, Mist and Paper
> apply to every app-owned surface, including editor text, links, sheets and the
> iPad sidebar. Profile and Account use open `ListSection` composition: sentence-case
> labels, 32pt section spacing and ordinary rows, with no enclosing fill, stroke or
> rounded clip, in a centred column no wider than
> `DocsSpacing.settingsColumnMaxWidth` (640pt) — Attachments and Connect take the same column
> (`chromeColumn`). Purposeful shapes remain for
> inputs, selected controls, attachment objects and native floating chrome. The
> editor keeps the available pane width and its normal 16pt body inset; no
> centered paper card or outer decorative gutter. On the Mac the text, title and
> subpages sit in a centred column no wider than `DocsSpacing.readingColumnWidth`
> (720pt): the editor widens its side insets rather than drawing a card.
>
> Document content (title, prose, tables, columns, cards and the read-only page) takes its
> fonts from `DocsDocumentFont`. On iPhone and iPad that is the token's text style, exactly
> `DocsFont`; on the Mac it is the token's own size, which on the Mac is about 15% over the handoff's
> (`DocsTypographySpec.documentSize`: body 20, title and H1 32), because Mac text styles are
> Mac-sized and would put a title above an H1 at a smaller size. App chrome keeps `DocsFont`, which on the
> Mac is a step above the Mac's text styles (`macChromeSize`: body 15, subhead 13).
>
> Theme (`schrift.theme`) is independent of Appearance (`schrift.appearance`,
> System/Light/Dark). Both new and existing installs default to White. White retains
> the established native neutral/indigo palette, rather than adopting the browser
> concept's slightly different White numbers. Mist uses light `#F2F3F6` / dark
> `#1C2028`; Paper uses light `#F6F1E7` / dark `#25231F`. Secondary light ink was
> darkened from the proposal to `#616676` (Mist) and `#666057` (Paper), so it clears
> 4.5:1 even on control/secondary fills. Feedback and identity hues retain their
> meaning. `textOnFill` is white in light appearance and dark canvas ink in dark
> appearance: this intentionally fixes White's previous low-contrast white labels
> on pale dark-mode primary controls. `textOnBrand` remains always-white for media
> overlays and is a separate semantic role.
>
> `ThemeStore` reads preferences without startup writes and skips unchanged writes.
> `SchriftApp` publishes the selected `AppTheme` through the defaulted `docsTheme`
> environment value. Each view consumes `theme.colors`; pure component resolvers,
> `blockTextAppearance` and inline link styling take an explicit theme argument
> (White by default). `DocsPalette` resolves semantic roles, never raw-number
> replacement: `#FFFFFF` can mean a page or an image-overlay label. Each adaptive
> `Color` captures its own value palette and resolves light/dark via native traits;
> there is no mutable process-wide theme. `DocsColor` remains the White compatibility
> wrapper for fixed preview specimens; live views use `DocsColors`.
>
> The native editor observes `docsTheme` and restyles its existing text view, block
> controls and inline chips in place.
> Theme selection never calls a document intent, dirty/save funnel, collaboration
> broadcast or navigation reset. No `.id(theme)` is used. Native navigation, tabs,
> keyboards, alerts, authentication web content and Liquid Glass keep their native
> behavior. Avatar identity colors also stay stable for collaboration awareness.
> A theme change during IME composition repaints only after commit, so marked text,
> its range and the selection are never touched. On iPad the split view's own
> container shows behind the status bar and around the floating sidebar;
> `HomeSplitView` paints it `surfacePage`. Only White's light page matched the system
> colour there, so its regression test runs on a local iPad (CI's iPhone skips it).
>
> Profile's Theme sheet shows one small document specimen per theme, drawn in that
> theme's palette, remains open to compare selections, and announces the selected row
> to VoiceOver. Its English copy uses the existing catalog fallback until a reviewed
> translation pass. The paired `ThemeSwatch` is used only in `ThemeCatalogPreview`,
> which supplies six isolated component specimens. `ThemeStoreTests`, `DocsThemePaletteTests` and
> `EditorThemeTests` cover persistence, contrast and mounted editor continuity;
> `ThemeFlowTests` exercises the production screens and exports native screenshots
> through the test-only host. `--theme-audit`, `--theme-white/mist/paper`,
> `--theme-dark` and `--theme-accessibility` belong only to that host. They add no
> shipping-app launch arguments or backend/theme synchronization.

> **Revised: 2026-10-05 — circular icon controls.** Every app-authored icon-only
> action uses a circular 44pt surface (32pt on Mac). `IconButton` size variants change the glyph
> (20/24/26pt), while its box stays 44×44pt (32pt with 16/18/20pt glyphs on Mac;
> see docs/standards/design-system.md). Sheet close and search clear use that
> same component. Text buttons, custom search fields and text-input surfaces use
> a 44pt minimum height (32pt on Mac) and grow with Dynamic Type. Native toolbar actions use
> `ToolbarIcon` template images, a circular border (the system's on iPhone and iPad, the app's own on the Mac) and fixed spacers between
> separate glass surfaces. The regular-width split view's document toolbar leads with a
> history pair — Back and Forward, each a `ToolbarIcon` the size of the bar's own actions,
> Forward being the Back chevron mirrored because the bundled glyph subset has no
> `arrow_forward` — shown once the trail holds a page and disabled at its ends. On the Mac
> the title bar's icons are neutral (`textSecondary`, brand only for the selected Done
> state), the open document's title and sync state sit at its leading edge, and the
> pages-tree button appears only while the sidebar is collapsed. Swipe actions also use circles when their captions are
> hidden at accessibility text sizes. Native toggles,
> segmented controls and navigation retain system metrics. Document checklist
> adornments retain their first-line alignment and row-pitch hit targets.
> The formatting bar (`NativeFormattingBar`) is one row of fixed 44pt circles (32pt on the Mac; the
> `Aa`, U, S and A letters grow with Dynamic Type only as far as the circle), off while the title field
> has focus (Return there moves the caret to the body), each
> acting on a single tap with no long-press variants; the first is the `Aa` style circle, whose menu
> turns the caret block into another type or inserts a block after it from the same list the `/` menu
> offers (`NativeTextStyleMenu`), and it scrolls horizontally wherever
> it is wider than the column rather than compressing the buttons or widening the
> editor. At a compact width that is a full-width strip that scrolls, and an end with more
> behind it fades over 24pt (`ScrollEdgeFade`), so a half-shown button reads as more to
> scroll; at a regular width the bar fits its buttons and sits centred, so the page does not
> end in a band of empty glass, and it falls back to the scrolling strip when large text stops
> the buttons fitting (`formattingBarFitsItsButtons`, `ViewThatFits`).
> [`standards/design-system.md`](standards/design-system.md) lists its buttons.
> On the Mac, while editing, the same buttons sit in a 44pt strip under the title bar
> (opaque page fill, a hairline below, groups split by separators) instead of the
> floating glass bar at the bottom, each with a tooltip and the title bar's hover fill; the
> slash menu opens at the caret there instead (it stays docked on iPhone and iPad, where a
> thumb expects it), and the inline pickers stay at the bottom.
> The Sketch component library
> (`Schrift/Schrift.sketch` in the `llun/sketch` repo) uses the same control
> dimensions and shapes.

> **Hide completed checklist items.** A page with a checklist offers **Hide completed** in its
> Options (the Mac "…" menu too) while it is being read; the same row reads **Show completed**
> once it is on. It starts off, and is remembered per document on this device once
> turned on. Enabled, it hides
> checked checklist blocks together with the images/attachments directly beneath
> each one (a queued photo stays visible), and only while something is hidden the page says so
> in one quiet footnote line above the body: **N completed items hidden** and an
> at-least-44pt **Show** button. The line remains visible for
> an all-completed list; the document is never presented as empty. A count-bearing reveal
> accessibility label, wrapping text and Dynamic Type
> make the preference reversible without depending on a checkbox that disappeared.
> Editing shows all blocks and omits the line and the Options row. The preference survives
> the mode swap and derives its rows/count afresh after every remote update.
>
> This is presentation only: no sorting, moving, markdown normalization, dirtying,
> saving or collaboration update. Block IDs and source indices are retained. The
> checkbox geometry and adjacent hit targets from PR #150 are unchanged. Because
> checklist chrome and filtering change canvas height, checklist mode swaps restore
> the first measured visible block at the top of the incoming viewport, rather than
> treating a filtered content offset as a full-document offset. If Done hides that
> block, the next visible survivor is used, then the previous; all-hidden or stale
> anchors fall back safely to the top. Ordinary documents keep the existing offset
> handoff. The isolated checklist host exercises production EditorView for mixed,
> all-completed, remote-reopened and long scrolled lists, including accessibility
> audits at default and Accessibility 3 sizes. The audits host the new production
> controls independently and exclude no findings; complete-editor tests separately
> verify discovery, all-hidden reveal, mode transitions and scrolling.

> **Living design document.** This covers a design-system refresh — the adaptive dark theme,
> in-app localization, layout-fidelity work, and read-only version history — plus
> two new user-facing features, all of which shipped. Kept current with the app;
> update it in place when behavior changes. See also
> [`architecture.md`](architecture.md) and [`AGENTS.md`](../AGENTS.md).

> **Revised: 2026-07-11 (post-implementation).** §3 and §5.7 below plan for
> **English and French** as primary/reviewed translations. As shipped, only
> **English** is the reviewed source: `Strings+fr.swift` carries the same
> "AI-generated translation — pending native-speaker review" header as the
> other eight non-English tables. Read every "English/French are primary"
> phrasing below as "English is primary" for the shipped state; the §5.7 body
> is kept as the original plan of record.

> **Revised: 2026-08-13 (the Home list could not scroll).** With more documents
> than fit the screen, the Home list would not scroll at all. The cause was the
> swipe gesture the 2026-08-08 revision below introduced: a SwiftUI `DragGesture`
> is *recognized* for every drag past its `minimumDistance`, whichever direction
> it went, and `SwipeRevealRow` then discarded the vertical ones inside
> `onChanged`. That reads as "the scroll view still wins" but is not — by the time
> the closure runs the recognizer has the touch, and `.simultaneousGesture` does
> not reliably keep an *ancestor* `ScrollView`'s pan alive on iOS 26. Home is the
> only screen whose rows cover the entire viewport, so it was the only one with
> nowhere left to start a scroll; the editor's Subpages section and the Pages
> drawer both have non-row areas to grab, which is why they looked fine.
>
> The drag is now a UIKit `UIPanGestureRecognizer` bridged in with
> **`UIGestureRecognizerRepresentable`** (`SwipeRevealGesture.swift`). It fixes the
> arbitration at the level it actually happens: the recognizer **refuses** — rather
> than ignores — a drag the axis lock proves non-horizontal, and its coordinator
> declares simultaneous recognition with the scroll view's pan as a
> `UIGestureRecognizerDelegate`. The pure geometry (`swipeDragAxis`,
> `swipeRevealOffset`, `swipeRevealSettle`, the widths) is untouched; what changed
> is where the axis decision runs.
>
> **Two things about the feel did change, both deliberately.** First, a row now
> claims itself (closing whichever sibling was open) when the *pan* begins, which
> can be a move before the axis lock has judged it — a pan commits at roughly the
> distance the gate uses, so a near-diagonal reaches `.began` first and is refused
> after. The old `DragGesture` never claimed until the drag had proved horizontal.
> The claim is handed straight back through `onCancelled`, so nothing is stuck;
> what a reader should expect is that a near-diagonal drag can close an open strip
> and nudge its row a point or two, where before it did neither. A plain scroll
> closes an open strip anyway, so this widens an existing behaviour rather than
> introducing one.
>
> Second, flick projection —
> `DragGesture.Value.predictedEndTranslation`, which has no UIKit equivalent — is
> now computed from the recognizer's velocity by `swipeFlickProjection`, at UIKit's
> **fast** deceleration rate rather than its normal scroll one. The normal rate
> projects ~0.5s of travel, which is right for throwing a long list and much too
> eager for a 144pt strip: it clears the 72pt open threshold on velocity alone at
> ~145 pt/s, so a row would settle open after almost any release that was still
> drifting. The fast rate asks for a real flick (~700 pt/s from a standing start).
> It is a feel constant and wants tuning on a device.
>
> The gesture's arbitration was previously called out as "verified by hand", and
> that is what let this ship. It has a suite now (`SwipeRevealGestureTests`).

> **Revised: 2026-08-15 (a hairline of the delete fill between sub-page rows).**
> Every row in the editor's **Subpages** list — and in the **Pages drawer** — drew a
> short coloured hairline at its top and bottom edge, on the trailing side, while
> every row was *closed*. It was the destructive swipe action's own fill, painted
> outside the row it belongs to.
>
> The strip is a `background` of the row, which bounds what it **measures** but not
> what it **paints**: a flexible frame clamps the proposal it is handed only as far
> down as its own child's ideal size, and an action button's 22pt glyph over a
> caption is ~45.7pt at the Large content size. Proposed a 44pt row it answers
> 45.7pt and overhangs ~0.8pt each side — points of it at accessibility text sizes,
> where the glyph grows and the row need not. Only rows at the **44pt tap-target
> floor** were affected, which is why the Home list looked fine throughout:
> `DocRow` is ~58pt and swallowed the overflow.
>
> `SwipeRevealRow` now `.clipped()`s the composed row, so it paints nothing outside
> its own bounds — the strip behind it *and* the content sliding off it, which
> previously drew over the list's gutter and, in the drawer, over the disclosure
> chevron beside it. `sizeThatFits` cannot see any of this (a background contributes
> nothing to measure however tall it draws), so it is pinned by rendering the row
> over clear margins and scanning them, with a negative control.

> **Revised: 2026-08-16 (Move on document rows and in the Options sheet).** Every
> document row's swipe strip gained a third action, **Move**, between Pin and
> Delete — Home, the editor's Subpages section and the Pages drawer, since the
> point of the feature is moving a document *between* those places — and the
> editor's Options sheet gained a matching row. Both open the same "Move to" picker
> sheet: a `SearchField` ("Search pages"), then **"Top level"** (withheld for a document already
> there, and for a server document until a root has been fetched to file it beside), then the pages
> as a tree that unfolds as the Pages drawer's does (`PagesTreeLayout`), a level fetched the first
> time it is opened. No card or divider, like every other list-bearing sheet here. Typing swaps the
> tree for a flat list from the server's search, first page only; clearing it brings the tree back as
> it was. A destination is a page the server lets this account file a child under
> (`childrenCreate`, the ability Add a subpage and the drawer's New page read); one that says no is
> left out, or drawn dimmed when it has subpages to open, and one whose response never named the
> ability is kept, since `false` there means "not said". The page being moved and everything under
> it are never offered. A destination's leading emoji takes the row's icon slot (see the tile rule
> above), so the title is not drawn twice.
> **No confirmation alert**, deliberately: choosing a
> destination *is* the deliberate step, and unlike a deletion a move is
> reversible in the same two taps. Errors render inside the picker so the user
> can pick somewhere else without losing the sheet.
>
> **Move and Delete are offered only where the document's server-supplied `abilities` allow
> them** — `move` for Move, `destroy` for Delete, two separate answers the server gives
> independently of `update`: an editor may edit a page it may not move, so nothing here reads
> `update` — on any surface that draws this strip, its context menu, the Options sheet or the
> Mac "…" menu. A locally-created document keeps both: its dictionary claims only what the
> server would allow for an id it has never seen, while re-parenting the record here is the
> move and dropping it is the deletion — which is why every surface asks
> `isLocalDocument` **for that row**, never a constant. A row with **no** abilities to ask (a
> screen opened without a list entry) offers neither: one missing source row fails closed
> everywhere, Add a subpage and the Share sheet's invite included.
>
> Two notes for whoever touches it next. The strip is now **at its width
> budget**, in the sense that matters: `swipeActionButtonWidth` is
> `max(44, min(72, rowWidth × 0.6 / count))`, so three actions on a
> 343pt row (a 375pt iPhone less the 16pt gutter each side) come to
> 68.6pt each, still under the 72pt base and comfortably over the 44pt floor, and
> the strip lands on exactly the 60% cap. An *open* strip therefore went from
> ~42% of the row to the full 60%. A fourth action does **not** overflow — the
> cap simply shrinks each button (51.4pt at that width) — so what a further
> addition costs is target size, not layout: the 44pt floor only starts winning
> below ~293pt of row width (a Display Zoom row is 288pt, so there the floor does
> win). `SwipeRevealRowTests` pins the three-action case at 343pt and does not catch a fourth
> action, which must be checked at 288pt by hand. And the glyph is
> **`account_tree`, not Material's own `drive_file_move`** — the bundled font is
> a subset of the glyphs the app uses, so a new icon means re-subsetting and
> committing the binary; that is a follow-up rather than a blocker, and the tree
> glyph reads correctly here since what a move changes is the document's place in
> the page tree. It always appears beside the localized "Move" label.

> **Revised: 2026-08-08 (swipe actions on document rows).** Document rows now
> offer **swipe-to-delete** — plus **pin/unpin on Home** — on three surfaces: the
> Home list, the editor's Subpages section, and the Pages drawer. (Shared and
> Search were deliberately left out of this pass.) Delete always confirms with an
> alert, reusing the Options sheet's own copy so the two routes to the same verb
> read identically; offline it queues a tombstone exactly as the sheet's Delete
> does, and the row stays struck through with its existing undo.
>
> The mechanism is a new hand-rolled DesignSystem component, **`SwipeRevealRow`**
> — *not* `.swipeActions`, which silently no-ops outside a SwiftUI `List`, and the
> app has none: every document list is a `ScrollView` + `VStack` + `ForEach`, which
> is precisely what gives these screens their flat, boxless rows. Converting to
> `List` would have restyled every screen and broken `PagesTreeDrawer`'s
> `.frame(maxHeight: .infinity)` row trick, which is only safe under a scroll
> view's unspecified height proposal.
>
> Three consequences worth knowing, all documented in full in
> [`standards/design-system.md`](standards/design-system.md): the drag is a **UIKit recognizer** with a
> decided-once axis lock, and it *refuses* non-horizontal drags rather than
> ignoring them (see the 2026-08-13 revision above); `SubpageRow` and the drawer's title were converted off `Button` to
> `.contentShape` + `.onTapGesture`, because a `Button` can still fire on touch-up
> after a swipe; and the action strip is a **`background` of the content, not a
> `ZStack` sibling**, or its `maxHeight: .infinity` buttons make the row claim the
> whole proposed height. Accessibility is re-declared by the wrapper
> (`children: .ignore` discards what the row composed) and the drawn strip is
> `accessibilityHidden`, or every row gains phantom VoiceOver stops.
>
> **Pin is Home-only** because `SubpageRow` and the drawer render no pinned state,
> so the action there would succeed with nothing to show for it. No new localized
> strings were needed — the Options sheet's `options.pin` / `options.unpin` /
> `options.delete` and the existing `pending_delete.undo` cover every label.

> **Revised: 2026-07-12 (Options sheet → flat menu).** The document **Options
> sheet** was redesigned to the handoff's updated `OptionsSheet`: a **flat,
> boxless, dividerless** list under a `SheetHeader` (inline `title2` title + a
> circular close button), replacing the grouped `ListSection` cards + `Done`
> nav bar. This **supersedes** the "keep dividers on the Options/Share menus"
> note in §8.3 and the "keep all rows / no presence banner / no close chrome"
> plan in §9.1: the sheet now shows only **Pin · Copy link · Share · Version
> history · Delete** (matching the handoff exactly), and **Copy as Markdown**
> and **Duplicate** — plus the `duplicateDocument` endpoint that backed the
> latter — were removed (Duplicate has since returned, above Delete, and **Share link**, the system
> share sheet with the page's address, sits under Copy link). The new `SheetHeader` component + the flat-sheet
> pattern are documented in [`standards/design-system.md`](standards/design-system.md); the Share and
> Version-history sheets were flattened onto the same pattern shortly after —
> see the next amendment.

> **Revised: 2026-07-12 (Share & Version-history sheets → flat menu).** The
> **Share** and **Version-history** sheets were migrated onto the same flat
> chrome: a `SheetHeader` (inline `title2` title + circular close) over a
> **boxless** body drawn on `surfacePage`, dropping the `NavigationStack` +
> `Done` toolbar, the `ListSection` cards, and every inter-row divider /
> section divider. Kept: their section-label eyebrows, Share's **bounded members
> list** (`ShareSheetLayout.membersMaxHeight`) and confirmation dialogs, and
> Version-history's pinned **"Restore on the web"** row. This **supersedes**
> §8.3's "inter-row divider stays for Share/Version-history" note (rewritten
> inline) and §8.4's present-tense description of these sheets as `NavigationStack`
> + "Done" wrappers. **Every menu/action/picker sheet now uses `SheetHeader`**
> (Options, Share, Version history, Appearance, Language); the two **form** sheets
> (Link editor, Re-auth) keep a `NavigationStack` + Cancel/Save toolbar — they
> host a form, not a list.
> Rows in these sheets have no dividers, and both sheets use `common.close` for the
> accessibility label. This
> is now a **standing rule**: *every list inside a sheet/dialog is flat* (boxless,
> dividerless, on `surfacePage` under a `SheetHeader`); grouped `ListSection`
> cards are reserved for the **tab screens** (Profile, Shared). See
> [`standards/design-system.md`](standards/design-system.md).

> **Revised: 2026-07-31 (iOS 26 minimum + Dynamic Type).** This is the first
> change of the **native-first / Liquid Glass** refresh, following a revised
> handoff whose governing rule is: *use the system component and its built-in
> behavior wherever one exists, themed with these tokens — custom chrome is a
> last resort, reserved for the editor canvas, live-collaboration presence, and
> document icons.* Two things landed here, both prerequisites for the rest:
>
> 1. **The deployment target moved 18.0 → 26.0** (`project.yml`). Standard
>    system components render Liquid Glass when built against that SDK, so the
>    floor buys the new look for native chrome with no `#available` fallbacks to
>    keep visually in sync. Nothing else in this change depends on 26.
> 2. **All text now scales with Dynamic Type**, which the handoff lists among
>    the platform behaviors you get free by staying native. The enabling
>    observation: the handoff's iOS sizes (34/28/22/17/16/15/13/12) *are* the HIG
>    defaults at the Large content size, so every token maps 1:1 onto a system
>    text style. `TypographySpec` gained a `textStyle`, `DocsFont.*` became
>    text-style-relative, and the app is unchanged at the default text size —
>    pinned by
>    `DocsTypographySpecTests.testEveryTokenSizeEqualsItsTextStyleDefaultAtTheLargeContentSize`.
>    Supporting pieces: `.docsTracking(spec, ratio)` scales letter-spacing (a
>    fixed `.tracking` in points drifts once text grows);
>    `scaledUIFont(_:for:dynamicTypeSize:)` (`UIFontMetrics`) scales the block
>    editor's UIKit fonts — rendered size only, so every `NSRange` stays a source
>    offset, and the size is an **argument** so the calling row can read
>    `@Environment(\.dynamicTypeSize)` and re-render when the setting changes
>    mid-document (a baked-in `UIFont` otherwise goes stale);
>    `docsScaledFont` covers the few component sizes off the HIG ramp (the 14pt
>    button label); `MaterialSymbol` scales by default (`scales: false` for
>    glyphs in hard-bounded boxes — `IconButton`, whose row shares a
>    fixed width budget); `DocIcon` scales glyph and box together from one
>    value; fixed `height:` around text became `minHeight:` (`DocsTextField`,
>    `SearchField`, `DocsButton`, `NavBar` — whose standard-mode title, drawn in
>    an overlay that cannot grow the row, also gained the large title's
>    single-line truncation); the Appearance detent and the
>    Share/Version-history/slash-menu height caps scale; the two text-heavy
>    fixed-detent sheets (Conflict, Link editor) gained scroll views so their
>    actions can't fall below the fold; and **`DocRow` stacks its title above its
>    metadata at accessibility sizes** (`rowUsesStackedLayout`) — its date holds
>    the layout priority, so sharing one line collapsed the title to `"A…"`.
>
> Still to come in this refresh: the native tab shell and toolbars, iPad tab
> parity, the native editor toolbar, the Account screen and the Pages tree.

> **Revised: 2026-07-31 (native tab shell, toolbars, system search, iPad
> parity).** The app's chrome is now the platform's, which is what actually
> delivers the handoff's Liquid Glass look — the system draws it when built
> against the iOS 26 SDK.
>
> **Revised: 2026-10-04 (Search reachable from Home; Profile final).**
>
> - **`MainTabView`** is the system `TabView` on iPhone and iPad (the Mac uses its
>   sidebar sources and a Settings sheet instead), with three ordinary
>   tabs: Schrift/Home, Shared, Profile. Profile is the final primary tab and
>   keeps its Account destination. No tab has the search role. The system still
>   supplies Liquid Glass, safe areas, the iPad tab strip and
>   `.tabBarMinimizeBehavior(.onScrollDown)`. Glyphs remain Material Symbols.
> - **Independent navigation per primary tab.** Compact Home and Shared have
>   separate paths; Profile keeps its account stack. Home's localized search
>   shortcut is a single accessibility button that pushes `HomeRoute.search`.
>   A result pushes the shared editor route above Search, so Back restores
>   Search, then Home. The editor hides the native tab bar while pushed.
> - **Search uses the system field**, always visible in the navigation bar
>   (`.searchable`, `.navigationBarDrawer(displayMode: .always)`). Submitting
>   records the term; the existing 250 ms query debounce remains. Recents and
>   Quick access stay page content. The shell retains its search model across
>   navigation and tab switches. Search remains server-backed; offline results
>   caching has not landed, and failures surface the existing friendly error.
> - **Regular-width iPad** keeps inline search in Home's split sidebar and opens
>   results beside the list. Compact iPad windows use the same pushed Search as
>   iPhone. The split view's create action and document identity are unchanged.
> - Tab roots use `.navigationTitle`, `.navigationSubtitle(serverHost)` and
>   `.toolbar`; Home's "+" remains a native toolbar action. Its icon-only create
>   action uses a Material Symbols template image and `.buttonBorderShape(.circle)`,
>   keeping the native glass surface circular on iPhone and iPad, including at
>   accessibility text sizes. A text glyph label makes the toolbar treat it as a
>   wider text action instead.

> **Revised: 2026-07-31 (native editor toolbar; the last custom chrome
> retired).** The editor was the one screen still drawing its own bars. It now
> uses the same system toolbar as everything else — `.inline` and title-less,
> because the document title is a large in-canvas header, not bar chrome.
>
> - **One toolbar in both modes.** `editorToolbarActions` gained `.done` and
>   swaps it into **Edit**'s slot while editing, keeping Options either way, and Share except on a locally-created
> document, which has no share URL and no accesses to list. The editing session no longer needs a bar of its own.
> - **The save status moved into the editing surface** as a slim row above the
>   canvas. `saveStatusDisplay` and its precedence rules are untouched — a
>   recorded conflict still refuses to claim a sync or offer a retry that would
>   only re-park — which is the part that matters; only where it renders changed.
>   `EditorSaveBar` is gone and `SaveStatusIndicator.swift` holds the resolver
>   and the view.
>   *(Superseded 2026-08-16: that slim row had no reading-mode counterpart and
>   appeared out of nothing on the first keystroke, so it moved again — into the
>   shared document header's status slot. The resolver and its precedence are
>   still untouched. See the revision at the end of this file.)*
> - **Presence while editing is a count badge** on the Options button
>   (`presenceBadgeCount`, suppressed offline since peer state is only as fresh
>   as the last socket message). Reading mode keeps the `PresenceBar` avatar
>   stack, which has room for one.
>   *(Superseded 2026-08-16: the document header is shared by both surfaces now
>   and draws `PresenceBar` in either mode, so the badge became a second copy of
>   the same fact one row above it and was removed. `presentedPeerCount` and its
>   tests remain as the freshness rule, applied on both surfaces — see the
>   revision at the end of this file.)*
> - **Back is the system's**, in both modes. Leaving mid-edit is safe because
>   `onDisappear` already flushes; the old `onBack` closure existed only to
>   drive a drawn button and is deleted.
> - **Deleted:** `NavBar` (+`NavBarAction`), `EditorSaveBar`,
>   `InteractivePopGesture` and its restorer modifier, `DocsSpacing.navBarHeight`
>   / `largeTitleBarHeight`, and the catalog's Nav Bar card. Nothing in the app
>   hides a navigation bar any more, which is what made the pop-gesture
>   workaround necessary in the first place.

> **Revised: 2026-07-31 (editor polish — real glass, subpage summaries).**
> Follows the native-toolbar change above.
>
> - **The editor's floating surfaces are real Liquid Glass.** The formatting bar
>   and the slash menu used `.ultraThinMaterial` plus a hand-drawn border and
>   shadow to approximate it; they now use `.glassEffect(.regular, in:)` and
>   share a `GlassEffectContainer`, so the system supplies the refraction, edge
>   and shadow and renders both in one pass. This is the standing rule now:
>   *glass is for surfaces that float over content, never for content itself* —
>   see [`standards/design-system.md`](standards/design-system.md).
> - **Subpage rows carry the handoff's one-line summary** under the title
>   (`Document.excerpt`, dropped when blank). The child-count chip
>   (`account_tree` + `numchild`) was already there.
>
> **Two kit items deliberately not implemented, with reasons:**
>
> - **Breadcrumbs** (the handoff's ancestor trail above the document title). The
>   trail is *document hierarchy*, not navigation history — the handoff computes
>   it by walking the tree — and the API exposes no ancestors route. `Document`
>   carries a treebeard `path`/`depth`, but resolving those to titles needs an
>   endpoint we can't verify against a server from here, and using the navigation
>   stack instead would be wrong the moment a document is reached from search or
>   an in-document link rather than from its parent. Deferred rather than shipped
>   with the wrong semantics.
> - **Dropping the reading-mode presence avatars.** The handoff's editor shows
>   presence *only* as the count badge on the options button. The app keeps the
>   `PresenceBar` avatar stack while reading (where there is room for it) and
>   uses the badge only while editing. Avatars carry *who* is present, which a
>   count cannot, and live collaboration is still being built out — trading that
>   away for mock fidelity would remove information from a feature that is not
>   finished yet.
>   *(Superseded 2026-08-16: the badge is gone entirely. The document header is
>   shared by both surfaces now, so the avatar stack is what presence looks like
>   in either mode — the same conclusion, reached without the badge.)*

> **Revised: 2026-07-31 (Account screen, flat Shared list, and the feedback
> registers).** The last of the screen-level handoff work.
>
> - **`AccountScreen`** is pushed from Profile's user row, which used to be a
>   static email line with nowhere to go. It is scoped to what `GET /users/me/`
>   actually returns (id, email, full name, short name, language): identity
>   hero, a display-only Profile section, a Sign-in section, and one link out to
>   the web app. The name and the email are stated once, in the hero: the Profile
>   section holds only the server's language, and only when there is one, and
>   Sign-in holds the server row. The handoff's role badge, organization, "member since",
>   photo-change control and editable name are **not** implemented — the API has
>   none of them, and rows that cannot be filled or controls that cannot save
>   would be worse than a shorter screen. Note the Language row here is the
>   *server* profile's language, distinct from the app's own UI language in
>   Preferences (which is never written back to the server).
> - **Shared is flat** — an uppercase count eyebrow over rows drawn straight on
>   the page, matching Home's sections. The grouped `ListSection` card it used
>   to sit in is gone.
> - **The four feedback registers now exist as the handoff defines them.**
>   *Alert* for destructive confirms (delete document, sign out, keep-server)
>   — these moved off `.confirmationDialog`, which is for choosing among
>   options, not for confirming one destructive verb. *Toast* for transient
>   confirmations ("Link copied", ~2s, glass). A toast may carry **one action**,
>   which is still a confirmation and not a question: the thing already happened
>   and the button only goes there ("A page was restored" → **Open**). One with an
>   action stays ~5s so the finger can reach it, and its button is its own
>   VoiceOver element (`children: .contain`) rather than being swallowed by the
>   message's static-text trait. A toast also gives **one light haptic** as it
>   arrives (`.sensoryFeedback`, on the message's new id, never on the way out);
>   Reduce Motion is about movement, so it does not silence it. *Skeleton* rows replace the spinner on a
>   first-load list, per the handoff's "no spinners on lists", and the editor's
>   first load is a page skeleton (`EditorLoadingPlaceholder`). *Callout* is
>   still unused and unbuilt: no screen calls for one.
> - The toast is owned by the **presenting** screen, not the sheets that raise
>   it — Options and Share both dismiss themselves in the same breath, and a
>   toast inside one would be torn down before it could be read.

> **Revised: 2026-07-31 (Pages tree drawer — the refresh complete).** The
> handoff's `DocTreePanel`, which it designed but never wired to an opener.
>
> - A **leading slide-in drawer** in the editor, opened from a toolbar button
>   beside back (it is a *left* panel, and the trailing group already has
>   three items). Root row = the open document, then its subpages, expandable
>   to any depth; the scrim closes it.
> - **Levels load lazily and cache-first.** Opening fetches the root's children;
>   each expand fetches that node's. Every level is read from
>   `DocumentChildrenCacheStore` before the network — the same store the
>   editor's own Subpages list fills — so a document you have already opened
>   has its level available offline. A failed fetch keeps whatever the cache
>   gave and says so; it never empties a level the user can see, and never
>   tears the editor down (it concerns a *different* document's children).
>   **"Work offline" is honoured the same way the document lists honour it** —
>   read through the view model's injected `UserDefaults`, and the network is
>   never reached at all, not attempted-and-caught.
> - **A level that failed with nothing cached collapses again**, and its error
>   is recorded per node rather than in one shared flag. Left expanded it would
>   render as a node with no children — indistinguishable from a leaf, with no
>   way back — and one shared flag would let a success elsewhere in the tree
>   silently clear a message about a level the user is still looking at.
>   Collapsed, the arrow returns, and tapping it is the retry.
> - **A created page only slots into a level that is actually known.** Appending to
>   an unloaded one would show, and durably cache, a fabricated one-item level
>   that hides the document's real children — and the cache is shared with the
>   editor's Subpages list, so the lie outlives the drawer. This is the same
>   rule, for the same reason, as `EditorViewModel.addSubpage`. A per-level
>   mutation stamp additionally drops a list fetch that started *before* the
>   create, whose snapshot would otherwise take the new page back off screen —
>   and the stamp is never bumped alone for a create that declined to append:
>   that blocks the in-flight fetch as well, *neither* writer fills the level,
>   and the drawer reports "no subpages" about a document that just got its
>   first one. Such a create asks for the level again instead.
> - A failed **create** is cleared when the drawer is reopened, not by the next
>   successful load. The view model is `@State` on the editor and outlives the
>   drawer, so without that a single failed create would keep reporting
>   itself over every later opening; clearing it on any load instead would let
>   an unrelated level erase a message the user is still reading.
> - **The disclosure arrow comes from `numchild`**, so it appears before a level
>   has ever been fetched. `pagesTreeRows` is the pure flattening rule and
>   carries the whole layout decision — including that an expanded-but-unloaded
>   node contributes nothing yet, so a slow level never collapses the ones above
>   it, and a cycle in server data terminates instead of overrunning the stack.
> - The arrow and the title are **separate controls**: collapsing a branch
>   should not navigate away from what you are reading. Both are floored at the
>   44pt tap target (`PagesTreeLayout.disclosureWidth`; the title's label fills
>   the row's height before taking its tap shape, or a 44pt-*looking* row would
>   only open from the middle strip of text). The chevron itself stays small —
>   this is `IconButton`'s pattern, tap target around glyph.
> - A row's identity is **the (parent, document) pair**, not the document id.
>   The tree is drawn from a session-local dictionary of levels, so a document
>   the server has re-parented can still sit in a stale level while its new
>   parent lists it too; keyed on the id alone those two rows collide in
>   `ForEach`.
> - Because it is an overlay rather than a sheet it gets **none of a sheet's
>   VoiceOver scoping for free**: the editor behind it is explicitly
>   `.accessibilityHidden` while it is open, and opening/closing posts a
>   screen-changed notification. A new modal-ish overlay owes the same — and
>   note that hiding the screen's body is **not** enough on its own: toolbar
>   content is hosted by the navigation bar as its own accessibility subtree,
>   so the bar buttons must be hidden with it or a swipe still reaches them
>   through the covering surface.
>
> **Deviation:** the drawer sits below the navigation bar rather than covering
> the full height as the mock does, so the toolbar (and its back button) stays
> reachable while the tree is open. The panel and its scrim are laid out inside the
> top safe area and never bleed past it (`pagesDrawerBleedEdges`); pinned to the overlay's top edge the panel
> drew up *behind* the bar and cut through the Share button, so the inset is the
> requirement, not a preference. **Still deferred:** breadcrumbs, for the
> reason recorded in the previous amendment — the API exposes no ancestors
> route, and the tree drawer does not change that.

## App identity

Schrift's **Soft relief** icon is a white fountain-pen nib that enters from the
top-right corner and points down-left. A lavender relief edge and a narrow
contact shadow give it depth against a violet field. The mark contains no
writing or paper, and its palette is drawn from the app's purple brand ramp.

**The icon is vector geometry, not a bitmap.**
[`docs/assets/app-icon/make-svg.mjs`](assets/app-icon/make-svg.mjs) is the
source of truth. It writes the SVG masters beside itself, and
[`export.sh`](assets/app-icon/export.sh) renders them into the asset catalog.
That script is local, macOS-only tooling (Node, Google Chrome, ImageMagick and
`sips`; set `CHROME` to point at another Chrome binary) and never runs in CI.
To change the icon, change a number in `make-svg.mjs` and re-export.
Never hand-edit the PNGs or regenerate them with an image model: the first
version was a generated bitmap, and its lumpy, asymmetric shape could not be
corrected because there was no source to edit.

The geometry, all in the 1024 canvas:

- **Axis** — the nib lies exactly on the diagonal `x + y = 1024`, so its body
  leaves through the top-right corner, cropped by both edges.
- **Breather hole** — centred on the tile, at (512, 512).
- **Tip** — at about (208, 816), inside the icon mask's safe area. The slit tapers
  from the hole and stops short of the tip, so the nib ends in one clean
  point. A slit that runs to the tip splits it into two tines, which blur
  together at small sizes.
- **Relief** — the same nib sheared 2.6° about its tip. The lavender edge
  therefore grows from nothing at the point to about 28 px at the shoulder,
  widening further toward the cropped corner.
- **Field** — a `#7F7CF7 → #5F5BE0 → #3F39B6` gradient with a faint bloom in
  the top-left. `DocsColor.brandLogo` tints the sign-in logo's shadow and
  follows the icon: in **light** it is the field's mid stop (`#5F5BE0`); in
  **dark** it is the dark icon's relief colour (`#7B79E8`, dark `brandFill`),
  because a dark field tone would make the shadow vanish against the dark page.
  Retune it whenever those change.

`AppIcon.appiconset` carries three opaque 1024×1024 sRGB PNGs:

- **default** — the violet field;
- **dark** — an ink field with a lavender nib and a `#7B79E8` relief edge
  (dark `brandFill`);
- **tinted** — a grayscale nib on black, which iOS recolours.

`SchriftLogo.imageset` uses the default and dark PNGs as its Any and Dark
appearances, so the sign-in screen follows dark mode. `ConnectView` displays
the logo at 72pt with a 17pt continuous corner radius. iOS masks the Home
Screen icon. Every bitmap therefore has square corners — rounding is applied
only at display time.

The masters also include the background and the nib as separate layers
(`layer-*.svg`). They are what an Icon Composer `.icon` would need for iOS 26's
Liquid Glass and clear appearances, which the asset catalog cannot express.
They are not wired up yet.

## 1. Goals

1. **Update all four tab pages** (Schrift/Home, Search, Shared, Profile) to match
   the handoff design and the four provided screenshots — including **layout
   fidelity** (header/nav-bar spacing, section gaps, grouped-list dividers, sheet
   scroll & detents), not just components and colors (see §8, Part 5).
2. **Appearance control** — a functional Light / Dark / System toggle in Profile,
   backed by a **complete adaptive dark theme** for the whole app.
3. **Language control** — a functional in-app language picker that **switches the
   app UI live** (no relaunch), covering **11 languages**, with the whole app
   localized.
4. **Version history** — the handoff's version-history sheet + its "Version
   history" entry in the Options sheet, both absent from the current app (§9).

## 2. Context (the audit)

The app was already built from an **earlier version of this same design system**:
the same `DocsColor`/`DocsColorHex` tokens and the same components
(`NavBar`, `TabBar`, `DocRow`, `ListRow`, `ListSection`,
`Badge`, `SearchField`, `Switch`, …). Consequently:

- **Home, Search, Shared already match** the handoff structurally, given the real
  Docs API. The design's per-row **emoji chips** and **collaborator-avatar
  stacks** come from the prototype's *fake* data. The real list API
  (`Document`) carries **no per-doc emoji and no member list**, so the app
  renders the default doc icon + chevron. We keep that — inventing emoji/avatars
  would be fabricating data. We match the design *language*, not the mock's fake
  content.
- **Profile** carries the real structural deltas, and hosts the two new features.

So "update all tab pages" is delivered by (a) two **app-wide** changes — the dark
theme and localization make every screen adaptive and translated automatically —
and (b) a focused **Profile** restructure. Home/Search/Shared layouts are **not**
otherwise churned.

## 3. Non-goals / scope boundaries

- **No fabricated per-row emoji or collaborator avatars** on the document lists —
  not in the API.
- **Document content is never translated.** Server-authored titles/body render as
  authored. Localization covers app **chrome** only.
- **Language is a local app-UI preference.** Selecting a language does **not**
  PATCH the server user's `language` (that governs server emails / rendered
  content and would be a surprising side effect). The server `language` field and
  `CurrentUser.languageLabel` are decoupled from the app UI language.
- **Translations beyond English/French are AI-generated** and must be marked as
  needing native-speaker review (see §5.7).
- No new third-party dependencies; no telemetry; no weakening of the security
  posture (per `AGENTS.md` Safety).

---

## 4. Part 1 — Full adaptive dark theme

The handoff ships **only a light palette**. We author a complete dark palette
derived from the Cunningham gray/brand ramps the tokens already come from.

### 4.1 Token architecture

- Add `DocsColorHexDark` — a caseless `enum` of `static let <name>: UInt32`, one
  **dark** counterpart for every token in `DocsColorHex` (same names).
- Add to `HexColor.swift`:
  ```swift
  extension Color {
      /// Adaptive color: resolves `lightHex` in light mode, `darkHex` in dark.
      init(lightHex: UInt32, darkHex: UInt32, opacity: Double = 1)
  }
  ```
  Backed by `UIColor(dynamicProvider:)` reading
  `traitCollection.userInterfaceStyle`. `hexColorComponents(_:)` stays the pure,
  tested primitive; the dynamic provider reuses it.
- The White `DocsColor.*` compatibility colors pair `DocsColorHex.<name>`
  with `DocsColorHexDark.<name>`. Live app views now use `theme.colors` from
  `DocsColors` and the matching `DocsPalette` roles; the original specimens used
  `DocsColor.*` directly (`ListRow`, `NavBar`, `TabBar`, `SearchField`, `DocRow`,
  every screen), this delivers dark mode with **zero call-site changes** there.

### 4.2 Style-resolver components need explicit dark values

`Badge`, `Button`, `IconButton`, `TextField`, `LinkReachPill` return **raw hex**
from a resolver and render via `Color(hex:)`. A global hex→hex map is impossible
(e.g. `#FFFFFF` is `surfacePage` **and** `surfaceRaised` **and** `textOnBrand`,
which need *different* darks; `#E2E2EA` is `borderDefault` **and** Badge's neutral
bg). So each `*StyleHex` struct gains **light + dark** raw fields:

```swift
struct BadgeStyleHex: Equatable {
    let backgroundLightHex: UInt32
    let backgroundDarkHex: UInt32
    let foregroundLightHex: UInt32
    let foregroundDarkHex: UInt32
}
```

The resolver fills both from `DocsPalette(theme:isDark:)` using the explicit theme;
the view renders `Color(lightHex:darkHex:)`. This keeps the convention — resolver
returns `Equatable` raw values, view converts to `Color` at render — and stays
unit-testable without SwiftUI. Resolver tests assert invariants over both the
light and dark fields (see §4.5), not per-variant hex mirrors.

`listRowTitleColorHex` (ListRow destructive/primary) also resolves raw hex →
route it through adaptive tokens / dark counterparts. `Avatar` accent backgrounds keep their hue in dark,
and the **accent palette is identical** in dark — every accent is dark enough for white initials. The
`brandFill` disc is the one fill that is lighter in dark, so it takes the solid-control ink there
(`avatarInitialsHex(on:)`, 4.5:1 on every theme and appearance).

### 4.3 The dark palette (authoritative values)

| Token | Light | Dark |
|---|---|---|
| surfacePage | `FFFFFF` | `16161C` |
| surfaceSunken | `F8F8F9` | `0E0E13` |
| surfaceRaised | `FFFFFF` | `202028` |
| surfaceMuted | `F0F0F3` | `2A2A34` |
| surfaceScrim | `1B1B23`@45% | `000000`@45% |
| textPrimary | `25252F` | `F4F4F6` |
| textSecondary | `5D5D70` | `B4B4C6` |
| textTertiary | `69697D` | `9494AA` |
| textDisabled | `A9A9BF` | `5A5A6B` |
| textOnBrand | `FFFFFF` | `FFFFFF` |
| brandFill | `5E5CD0` | `7B79E8` |
| brandFillHover | `4844AD` | `8F8DF2` |
| brandFillSoft | `DDE2F5` | `2C2C50` |
| brandFillSubtle | `EEF1FA` | `1E1E33` |
| sidebarSelection | `DDE2F5` | `2C2C50` |
| textBrand | `3E3B98` | `A9ADF9` |
| textBrandSecondary | `534FC2` | `9195FC` |
| brandLogo | `5F5BE0` | `7B79E8` |
| borderDefault | `E2E2EA` | `2E2E38` |
| borderStrong | `D3D4E0` | `3C3C48` |
| borderFocus | `8184FC` | `9CA0FF` |
| info | `0069CF` | `5AA9F0` |
| success | `027B3E` | `4FB878` |
| warning | `BC4200` | `E6915F` |
| danger | `D7010E` | `F4796E` |
| infoSoft | `D5E4F3` | `12283F` |
| successSoft | `CFE4D4` | `12301E` |
| warningSoft | `F1E0D3` | `35220F` |
| dangerSoft | `F4DFD9` | `3A1A17` |
| dangerStrong | `C00100` | `F4796E` |
| info650 | `0D4EAA` | `5AA9F0` |
| success650 | `006024` | `4FB878` |
| warning650 | `9E2300` | `E6915F` |
| gray050 | `F0F0F3` | `202028` |
| gray100 | `E2E2EA` | `2E2E38` |
| gray300 | `A9A9BF` | `565663` |
| gray350 | `9C9CB2` | `6C6C80` |
| gray450 | `828297` | `8A8A9E` |
| gray600 | `5D5D70` | `B7B7CB` |
| accent* (all) | (unchanged) | (unchanged) |

Rationale: surfaces form an elevation ladder in dark
(sunken `0E` < page `16` < raised `20` < muted `2A`); text inverts to near-white
ramps; brand/link inks **lighten** for contrast on dark; feedback foregrounds
lighten while their soft backgrounds darken; the neutral badge foreground
(`gray600`) flips to a light gray because its chip (`gray100`) is now dark.

### 4.4 Applying the appearance

- `enum AppAppearance: String, CaseIterable, Sendable { case system, light, dark }`
  with `colorScheme: ColorScheme?` (`nil` for `.system`) and a localized label.
- `@MainActor @Observable final class AppearanceStore` — persists
  `schrift.appearance` (UserDefaults, `schrift.` preference prefix), injected via
  `.environment`, default `.system`. Takes `userDefaults: UserDefaults = .standard`.
- Applied once at the app root (`RootView`/`SchriftApp`) via
  `.preferredColorScheme(appearanceStore.selected.colorScheme)`.

### 4.5 Tests (Part 1)

- `DocsColorTokenInvariantTests` — token values are visual and are not
  unit-tested (they are checked in the `#Preview` catalogs and Sketch); this file
  pins the relationships that can regress: ink-on-fill contrast in light and dark,
  dark differing from light for neutral surfaces and text, the dark elevation
  ladder, the mode-independent accent palette, and — for the Mac sidebar's
  `sidebarSelection`, which no single theme's raw values define — title ink readable
  on it, the date's own ink (`sidebarSelectionDateInk`) readable there too, and a
  visible step off the sidebar on all six theme/appearance pairs.
- Resolver tests (`BadgeStyleResolverTests`, `ButtonStyleResolverTests`,
  `IconButtonStyleResolverTests`, `TextFieldStyleResolverTests`,
  `LinkReachPillTests`) — assert invariants (readable ink on its fill in both
  modes, distinct variants, dark differing from light for each fill), not
  per-variant hex mirrors. Only the `Button` and `IconButton` resolver tests
  also pin "no background/border where none is promised".
- `AppearanceStoreTests` — default `.system`; persistence round-trip;
  `colorScheme` mapping (isolated `UserDefaults(suiteName:)`).

---

## 5. Part 2 — Localization (full app, 11 languages, live switching)

### 5.1 Languages

| Enum case | Code | Autonym |
|---|---|---|
| english | `en` | English |
| french | `fr` | Français |
| spanish | `es` | Español |
| german | `de` | Deutsch |
| italian | `it` | Italiano |
| dutch | `nl` | Nederlands |
| portuguese | `pt` | Português |
| slovene | `sl` | Slovenščina |
| thai | `th` | ไทย |
| chineseSimplified | `zh-Hans` | 简体中文 |
| chineseTraditional | `zh-Hant` | 繁體中文 |

`enum AppLanguage: String, CaseIterable, Identifiable, Sendable` — `code`,
`autonym`, `locale: Locale`. Pure value type, no concurrency annotations.

### 5.2 Catalog — in-code, not `.lproj`

Translations live in Swift, not `.lproj`/String Catalog. This is the on-brand
choice for this repo (hand-written, pure value code, zero XcodeGen resource
friction), makes **live switching trivial**, and makes **completeness testable**.

- `enum L10n` namespace. Keys are an enum:
  `enum L10n.Key: String, CaseIterable { case home_title = "home.title", … }`.
  Centralizing keys enables the completeness test and prevents typos.
- One table per language: `enum Strings_en { static let table: [L10n.Key: String] }`
  … `Strings_zhHant`, each in its own file (`Strings+en.swift` …
  `Strings+zhHant.swift`) under `Localization/` in the package.
- Resolution: `table[language]?[key] ?? Strings_en.table[key] ?? key.rawValue`
  (English is the guaranteed fallback).

### 5.3 LocalizationStore + live switching

- `@MainActor @Observable final class LocalizationStore` — persists
  `schrift.language`; injected via `.environment`; takes
  `userDefaults: UserDefaults = .standard`.
- Resolution API:
  - `func string(_ key: L10n.Key) -> String`
  - `func string(_ key: L10n.Key, _ args: CVarArg...) -> String` (uses
    `String(format:locale:...)` with the current locale)
  - plural helper (see §5.5)
- **Live re-render:** `string(_:)` reads `self.language`; called inside a view
  `body`, `@Observable` records the dependency, so changing `language`
  re-renders. Each screen also reads the store from
  `@Environment(LocalizationStore.self)`, so its whole body re-evaluates.
- Root sets `.environment(\.locale, store.locale)` so
  `RelativeDateTimeFormatter`/date formatting re-localizes live too
  (`documentRowDate` takes a `Locale`).
- Ergonomics: a thin helper so call sites stay terse — a free function
  `Text.localized` alternative or a small wrapper `L(key)` bound to the
  environment store. Views read the store once (`@Environment`) and resolve via
  it.

### 5.4 Default language selection

First launch only: pick the best match of `Locale.preferredLanguages` against the
11 supported codes (script-aware for `zh-Hans`/`zh-Hant`), else English.
The user's explicit choice persists thereafter and always wins.

### 5.5 Plurals

Explicit `.one` / `.other` key variants (plus Slovene-only `.two` / `.few`) and a
small per-language plural selector (`enum PluralRule`): `zh-Hans`, `zh-Hant`, `th`
are **other-only**; **Slovene** uses the full CLDR `one`/`two`/`few`/`other` set
(including the dual — `i%100`: 1→one, 2→two, 3–4→few, else other); the rest are
one/other. `plural(_:one:other:two:few:)` takes `two`/`few` as optional keys that
only Slovene resolves and otherwise fall back to `other`, so only the Slovene table
defines those forms. Applies to the handful of counted strings (search results
count, "N documents", "Shared with N people").

### 5.6 String extraction inventory

Every user-facing literal becomes an `L10n.Key`, across: Connect/login
(`ConnectView`, `ServerURLInput`, `WebLoginView`, `WebLoginSheet`,
`ReauthenticationSheetView`),
Home/`DocumentListView`, Search, Shared, Profile, Options sheet, Share sheet,
Version history, Editor chrome (`EditorScreen`, save bar, slash menu labels,
formatting bar accessibility, link editor), `OfflineBanner`, and all friendly
error strings (`"Couldn't … Please try again."`). The plan will produce the
exhaustive key list; the completeness test guarantees no key is missing in any
language.

### 5.7 Translation generation

Translations are produced with a multi-agent workflow — one translator + one QA
reviewer **per language** over the canonical English key→value map — for coverage
and consistency. **English and French** are treated as primary; the other eight
are **AI-generated and flagged in the spec/PR as needing native-speaker review.**
Terminology is pinned to a short glossary (Schrift, document/doc, server,
Pinned/Shared, sign out) so it stays consistent across screens.

### 5.8 Tests (Part 2)

- `AppLanguageTests` — codes, autonyms, default-selection matching (incl. Chinese
  script variants).
- `LocalizationStoreTests` — resolution, English fallback for a missing key,
  persistence round-trip, format-arg substitution, locale exposure (isolated
  `UserDefaults`).
- `StringsCompletenessTests` — **every** `L10n.Key` present in **every** language
  table; and placeholder/format-specifier parity across languages (same `%@`/`%d`
  count per key).
- `PluralRuleTests` — rule selection per language.

---

## 6. Part 3 — Profile restructure & the two pickers

Final Profile structure (matches the screenshot exactly):

1. **USER** — one static row: `account_circle` + email (no chevron, not tappable).
2. **PREFERENCES** —
   - **Appearance** (`moon`) → value = current appearance → opens Appearance sheet.
   - **Theme** (`contrast`) → value = current theme → opens Theme sheet.
   - **Language** (`translate`) → value = current language autonym → opens
     Language sheet.
3. **OFFLINE** (footer: what Work offline uses) —
   - **Work offline** (`cloud_off`) → `Switch` (`schrift.workOffline`).
   - **Download all pages** (`OfflineDownloadRow`) → one row whose title, count and trailing word
     follow the download: nothing yet, Stop with a progress bar, Continue, Update.
4. **SERVER** (footer: web-session explainer) —
   - Server row: `dns` + host + `Connected`/`Offline` `Badge`. **Plain information** —
     no chevron and nothing to tap: it used to raise the sign-out alert, which
     reads as a screen to open and then asks to sign you out.
   - **Server version** row: `deployed_code`-equivalent + version (from `GET
     /config/`, §7). Hidden if unavailable.
5. **ABOUT** — `Version` row (app short version string).
6. **Sign out** — destructive row → the sign-out confirmation: it signs out of Schrift and of
   the server's web session (**Sign out in both places**).

**Deletions (confirmed with user):**
- The tappable **account banner** (avatar + name + email) → replaced by the static
  email row.
- **`AccountScreen.swift`** and its route: remove the `HomeRoute` enum (its only
  case was `.account`), the `.navigationDestination(for: HomeRoute.self)`, and
  the `onOpenAccount` param/closure on `ProfileScreen`/`HomeView`.
  `ProfileViewModel` is retained (supplies the email).
  > **Superseded 2026-07-31.** The revised handoff specifies an Account screen,
  > so it is back — `Features/Profile/AccountScreen.swift`, pushed from the
  > Profile user row via `NavigationLink(value: ProfileRoute.account)` with the
  > destination registered in `MainTabView`. It is trimmed to what `/users/me/`
  > actually returns (see the 2026-07-31 amendment near the top of this file).
  > `HomeView` no longer exists either; its shell is `MainTabView`.
- The **Support** section (Help & feedback, Privacy policy) → replaced by the
  ABOUT → Version row.

**Pickers** (match the handoff `Sheet` + `OptionPicker`: grabber, title, close,
option rows with leading icon + title + trailing checkmark on the current
choice; selecting closes):
- **Appearance sheet** — Light (`sun.max`), Dark (`moon`), System
  (`circle.lefthalf.filled`). Writes `AppearanceStore`.
- **Language sheet** — 11 languages by autonym, checkmark on current. Writes
  `LocalizationStore`; the whole app re-renders live.
- Presented with SwiftUI `.sheet` + `.presentationDetents([.medium])` (matching
  the app's existing sheet convention), each a small reusable view
  (`AppearancePickerSheet`, `LanguagePickerSheet`) with a pure
  option-list body so it is previewable and testable.
- **Mac:** Settings shows Appearance, Theme and Language as pop-up menus
  (`Picker`, menu style, label hidden) in the row's trailing slot instead of
  these sheets, so no sheet opens over the Settings sheet.

**iPad:** `HomeSplitView` gets the same appearance/language behavior via the
shared environment stores; it does not reference the account route (verified), so
no split-view route cleanup is needed beyond the shared injection.

### 6.1 Tests (Part 3)

- `ProfileScreen` option-model tests (pure): language options and checkmark
  selection logic. Appearance option labels/icons are visual lookup tables and are
  not unit-tested; the persisted selection and `colorScheme` mapping are covered
  by `AppearanceStoreTests`.
- Snapshot-free assertions on the picker view models / pure helpers (no UI
  snapshotting — consistent with the repo).

---

## 7. Part 4 — Server config endpoint

- `struct ServerConfig: Codable, Equatable, Sendable { var version: String? }`
  decoding `RELEASE_VERSION` (defensive `decodeIfPresent`).
- `extension DocsAPIClient { func serverConfig() async throws -> ServerConfig }`
  → `GET config/` (relative, trailing slash, via the shared `get` primitive;
  path resolves under the client's `/api/v1.0/` base — no leading slash).
- `ProfileViewModel` loads it best-effort (tolerate failure → hide the row), same
  pattern as `currentUser()`.
- Tests: `ServerConfigClientTests` (method `GET`, path `config/`, decode; missing
  version tolerated) via `MockURLProtocol`.

---

## 8. Part 5 — Layout & interaction fidelity

Matching the handoff is as much about spacing, scroll behavior and list styling
as it is about tokens. All numbers below are lifted from the handoff JSX (the
authoritative source per the bundle README) and the `tokens/spacing.css` /
`radius.css` scales. The four inline screenshots are renders of this same JSX, so
JSX and screenshots agree; where a value differs from the current app it is a
fix.

### 8.1 Header / nav-bar spacing (all four tabs)

**Superseded 2026-07-31** — the drawn `NavBar` is gone. Every screen uses the
system navigation bar (`.navigationTitle` / `.navigationSubtitle` / `.toolbar`),
which handles the large-title collapse, spacing and scroll-edge behavior this
section was specifying by hand. Kept below as the record of what the handoff
asked for. See the amendments at the top of this document.

The (former) `NavBar` always rendered a fixed **44pt top row**, even in large-title
mode with no back button and no leading view. Result: Search/Shared/Profile carry
~44pt of dead space above the large title, and Home's "+" sits in that empty bar
instead of beside the title. The handoff collapses that row and lays the large
title out compactly. Target (from `NavBar.jsx`):

- **Collapse the top row** when `largeTitle && back == nil && leading == nil`
  (all four tabs): it contributes **0** height. Keep the 44pt row only when a
  back button or leading view exists (standard mode is unchanged).
- **Trailing actions render inline with the large title**, right-aligned, in the
  same row — not in a bar above it. Gap **12pt** between the title and the
  trailing group; **2pt** within the group. (Home's "+" `IconButton`; the other
  three tabs have none.)
- Large-title block padding **`10 / 16 / 10`** (top / sides / bottom) when there
  is no back/leading; **`2 / 16 / 10`** when there is. Title
  `DocsFont.largeTitle` (34pt) with `DocsTracking.tight`. Subtitle
  `DocsFont.subhead`, `textTertiary`, **2pt** above it.
- **No bottom border** on the tab nav bars: all four screens pass `border={false}`
  in the handoff, so `showsBorder: false`. (The app's **solid-white** bar fill is
  a deliberate, documented anti-seam choice and is *kept* — we do **not**
  reintroduce the frosted-glass translucency.)
- `NavBar` gains a pure helper `navBarShowsTopRow(largeTitle:hasBack:hasLeading:)`
  so the collapse rule is unit-testable, and a `largeTitleTrailingActions` path
  so trailing actions move into the title row in large-title mode.

The two large-title-with-back users (`AccountScreen`) are being removed (§6), so
the only large-title screens after this change are the four tabs — all
back-less — and they all get the compact header.

### 8.2 Screen content spacing

Already matches the handoff and is preserved: scroll-content inset **`4 / 16 /
16`**; **12pt** below the search field; **18pt** below the segmented control;
section header padding **`0 / 8 / 4`**; grouped-list side gutter **20pt**
(`gutterGrouped`). Any ≤2pt drift found while implementing is aligned to these
values; no structural change.

### 8.3 Grouped lists & dividers (the "no divider between items" fix)

The handoff `ListSection` defaults to `divided={true}` (a 1pt `border-default`
hairline between rows, inset **52pt** when the row has a leading icon, else
**16pt**), but **every multi-row section on the tab screens turns it off**:

- **Shared** documents list — `divided={false}`. The shared rows are flat (no
  inter-row dividers).
- **Profile** — Preferences and Server sections are `divided={false}` in the
  handoff → flat rows, no inter-row dividers. (Single-row
  sections — User, About, Sign out — have no dividers regardless.)
- **Home** document sections are already flat (correct — keep).

So after this change no tab screen draws inter-row hairlines. This is a
deliberate match to the design system and the screenshots; it is reversible by a
single `divided:` flag if a later review prefers iOS-style separators.
The original `ListSection` card styling (surface-raised, 1pt border, `radius-lg`, header
padding `0/16/6`, footer padding `6/16/0`) already matches and is preserved (still
used by the Shared and Profile tab screens). (The **Options, Share, and
Version-history sheets** were later flattened to boxless, dividerless menus under
a `SheetHeader` — see the 2026-07-12 amendments at the top and the flat-sheet
pattern in [`standards/design-system.md`](standards/design-system.md).)

### 8.4 Sheets & scrolling (the "share dialog scroll" fix)

Handoff sheets (`chrome.jsx` `Sheet`) are **bottom sheets** with a grabber, an
inline title, a scrollable body bounded by a **detent**, and bottom padding for
the home indicator. *(Superseded "before" snapshot — the state this part fixed:)*
the Share / Options / Version sheets originally presented as full-height
`.sheet`s (no detent, no drag indicator) wrapping a `NavigationStack` + "Done",
with all content in one scroll view — so a long member list pushed the primary
**Copy link** action below the fold. (They now use `.presentationDetents` + a
`SheetHeader`; see the 2026-07-12 amendments at the top.)

Target:

- Present Share, Options, and Version-history sheets with **`.presentationDetents`**
  + **`.presentationDragIndicator(.visible)`** (the grabber). Detents mirror the
  handoff: Share ≈ `.large`, Options ≈ `.medium`, Versions ≈ `.medium`
  (`.fraction` used where a closer match is wanted). This is SwiftUI-native — no
  hand-built grabber/close chrome — matching the handoff's *behavior* while
  staying on-platform.
- **Share sheet keeps its primary action reachable.** The invite field stays
  pinned at the top; the **members list scrolls in a bounded region**
  (`maxHeight` ≈ 208pt like the handoff, via an inner scroll / `.frame(maxHeight:)`),
  so the link access row and the **Copy link** pill remain visible without
  scrolling the whole sheet. This is the concrete scroll fix.
- Sheet bodies respect the **bottom safe area** (home indicator) so no control
  sits under the indicator.
- The new **Appearance** and **Language** picker sheets follow the same pattern:
  drag indicator + inline title + scrollable option list, with a **fitted**
  detent for Appearance (3 rows) and `.medium` for Language (10 rows, scrolls).

### 8.5 Tab bar

**Superseded 2026-07-31** — the drawn `TabBar` component is gone. Top-level
navigation is the system `TabView` (`MainTabView`), which renders the handoff's
floating Liquid Glass capsule itself. See the
amendment at the top of this document.

### 8.6 Layout tests

Layout is verified primarily via the component `#Preview` catalogs (light **and**
dark) and a manual run. Pure helpers are unit-tested where they exist:
the divider leading-inset rule (`52` with a leading icon, else `16`), the
editor's toolbar-action table (`editorToolbarActions`) and presence-freshness
rule (`presentedPeerCount`), and the sheet detent/`maxHeight` constants.
(`navBarShowsTopRow` went with `NavBar`; the system bar owns that behavior now.)

## 9. Part 6 — Version history

The handoff includes a **Version History** sheet (`VersionHistorySheet.jsx`),
opened from a **"Version history"** row in the Options sheet — the current app has
**neither**. This part adds both.

### 9.1 UI

- **Options sheet** gains a `ListRow` — `clock.arrow.circlepath` + "Version
  history" + chevron — that presents the version-history sheet. *(Superseded by
  the 2026-07-12 amendment: the Options sheet was later flattened to the
  handoff's `OptionsSheet` — a boxless, dividerless list of only Pin, Copy link,
  Share, Version history, and Delete; Copy as Markdown and Duplicate were
  removed; Duplicate has since returned, above Delete. The "N people editing" presence banner is still **not** added — it
  needs live-presence data the app doesn't have, same call as the row emojis /
  avatars in §2.)*
- **Version-history sheet** matches `VersionHistorySheet.jsx`: a bottom sheet
  (detent + drag indicator, per §8.4) whose **only scrolling region is the
  version list** (`maxHeight` ≈ 340pt); a flat, chronological list, newest first;
  each row shows the timestamp (`DocsFont.body`), the newest is labeled **"Current
  version"** (`success`), older rows carry a **"Restore"** pill
  (`brandFillSoft` bg / `textBrand`, pill radius). Fully localized + dark-adaptive
  like everything else. Each row is **one** VoiceOver stop — the timestamp, its
  relative date and the "Current" marker are one fact about one version — with the
  newest marked selected.

### 9.2 Data — versions list (the guaranteed deliverable)

- `struct DocumentVersion: Codable, Equatable, Sendable, Identifiable`
  — `id: String` (the S3 `version_id`), `lastModified: Date`, `isCurrent: Bool`
  (`decodeIfPresent ?? false`).
- `extension DocsAPIClient { func documentVersions(documentID:) async throws ->
  [DocumentVersion] }` → `GET documents/{id}/versions/`, decoding the Docs
  backend's `{ versions: [...] , … }` wrapper. Trailing slash, lowercase UUID,
  via the shared `get` primitive.
- A `VersionHistoryViewModel` (`@MainActor @Observable`) loads best-effort,
  friendly `errorMessage` on failure, `isLoading` gate. Timestamps render with
  the current locale (relative or absolute per the design's `when` style).
- Tests: `VersionEndpointsClientTests` (method/path/decode incl. `is_current`,
  empty list) via `MockURLProtocol`; VM load + error-path tests.
- **Docs 6 removed `versions/`** (history moved into its collaboration server, which
  the app does not read). The route's Django HTML 404 (`.routeNotFound`) is not shown
  as an error: `VersionHistoryViewModel.isHistoryOnWebOnly` makes the sheet say
  "This server keeps version history on the web." (secondary text, like the offline
  explanation) above its unchanged "Restore on the web" row, and suppresses the
  empty-list caption. A JSON 404 (the document) and every other failure keep the
  red `versions_error`. The new string is English-only until a translation pass.

### 9.3 Restore — verify-gated, funneled through the save path

**Constraint:** the app has a Yjs **encoder only, no decoder**, and it reads
current content as **server-rendered markdown** (`formatted-content/`). A
version's stored `content` is **base64 Yjs**, which the app cannot turn into
markdown. So restore cannot go through the normal markdown → encode save.

**Mechanism (feasible without a decoder):** re-PATCH the version's *own stored
Yjs bytes* back as the current content — the app never has to understand them:

1. Serialize with `DocumentSaveCoordinator`: require no unsaved local edits
   (flush/settle any in-flight save first) so restore can't race a save or be
   clobbered by one.
2. `GET documents/{id}/versions/{version_id}/` → the version's base64 content.
3. `PATCH documents/{id}/content/` with those exact bytes (the same primitive the
   save uses).
4. Trigger the editor's existing coordinator-aware **reload** (`refresh()`), so
   the restored content re-renders from `formatted-content/` and the content
   cache updates through the normal revalidation path (respecting
   `mayPredateSave`).

This reuses the safe, tested save/reload plumbing and never fabricates Yjs.

**Verification gate:** the exact `versions/` and `versions/{id}/` response shapes
must be confirmed **on-device against `docs.llun.dev`** (the Simulator's HTTP/3
quirk notwithstanding) before restore ships, because they are not exercisable
from unit tests alone. If the retrieve endpoint does **not** return usable
content bytes, restore is **not shipped this pass**: the sheet ships **read-only**
(list + "Current version", no Restore pill), and restore-on-the-web is offered
instead — the list is valuable on its own and carries no risk to the
full-overwrite save. This split keeps §9.2 unconditional and isolates the only
uncertain piece.

- Tests: `restoreDocumentVersion` client test (fetch-then-PATCH sequence, order
  pinned via `RequestRecorder`); VM restore success/failure; a regression test
  that restore is blocked while `isDirty` / a save is in flight.

## 10. Cross-cutting integration

- **Injection point:** `SchriftApp`/`RootView` own `AppearanceStore` +
  `LocalizationStore` (as `@State`), inject both via `.environment`, apply
  `.preferredColorScheme` and `.environment(\.locale,)` at the root so **every**
  screen (Connect, Home tabs, Editor, sheets, iPad split) inherits them.
- **project.yml:** no new bundled resources (in-code catalog). Add
  `CFBundleLocalizations` (the 10 codes) + `CFBundleDevelopmentRegion = en` via
  `INFOPLIST_KEY_*` so the OS advertises supported languages; regenerate with
  `xcodegen generate`. (Functionality does not depend on this — the custom
  resolver does the work — but it keeps Settings/App Store metadata honest.)
- **Formatting/CI:** `swift format --recursive --in-place Schrift SchriftTests`;
  full suite green on iPhone simulator; docs updated in the same change.

## 11. Docs to update in this change

- **[`standards/design-system.md`](standards/design-system.md)** and
  **[`standards/localization-and-appearance.md`](standards/localization-and-appearance.md)** — new conventions: adaptive color tokens
  (`DocsColorHexDark` + `Color(lightHex:darkHex:)`), the resolver light+dark
  contract, the `AppearanceStore`/`LocalizationStore` injection rule, the in-code
  localization catalog + completeness test, the "language is a local app
  preference, content is never translated" rule, and the layout rules from §8
  (large-title header collapses its top row and inlines trailing actions;
  tab sections are dividerless; sheets use detents + a bounded member list).
- **`README.md`** — mention dark mode + language support.
- **Living doc** [`architecture.md`](architecture.md) — note dark mode +
  localization in the design summary.

## 12. Risks & mitigations

- **Translation quality** (Thai/Chinese/etc. are AI-generated) → flagged for
  native review; completeness + placeholder-parity tests prevent structural
  breakage; English fallback prevents blank UI.
- **Dark palette taste** → validated via component `#Preview` catalogs in both
  schemes; values are centralized so a later tweak is one table.
- **Live-switch reactivity** relying on `@Observable` dependency tracking → the
  store is read from `@Environment` at each screen root, guaranteeing body
  re-evaluation; covered by manual verification and store tests.
- **Big diff** (every string touched) → landed test-first, screen by screen; the
  translation fan-out is mechanical over a frozen English key set.
- **Shared `NavBar` change** touches every large-title screen → after §6 only the
  four back-less tabs remain large-title, so the collapse rule applies uniformly;
  the standard (non-large, with-back) path is left untouched and its `#Preview`
  guards it.
- **Dividerless tab sections may read as under-separated** to some eyes → it is a
  faithful match to the handoff and reversible via one `divided:` flag; validated
  against the screenshots in both color schemes.
- **Version restore touches the safety-critical save path** and depends on
  unverified backend response shapes → the versions **list** ships unconditionally
  (no save-path risk); **restore** is verify-gated on-device, funnels through the
  coordinator (no in-flight save), re-PATCHes the version's own bytes (never
  fabricated Yjs), and falls back to read-only + web-restore if the endpoint
  can't supply usable content (§9.3).

## 13. Definition of done

Per [`AGENTS.md`](../AGENTS.md#task-workflow--start-here): swift-format run; full suite green locally and on CI
(`Build & Test`); new behavior test-covered; docs updated in the same change; PR
title a Conventional Commit; PR review loop run and threads resolved.

> **Revised: 2026-08-01 (accessibility pass).** Cleanup after the native-first
> refresh, from an audit of the completed series.
>
> - **A 44pt frame is not a 44pt tap target.** A plain `Button` hit-tests the
>   shape its label *draws*, so a row whose label is `HStack { icon; title;
>   Spacer() }` was tappable on the glyphs alone — the `Spacer` and the padding
>   were dead however tall the frame said it was. Every interactive row now ends
>   its label with `.contentShape(Rectangle())`, and a label filling a taller
>   container takes `.frame(maxHeight: .infinity)` first (a `Text` is only as
>   tall as its line) — and a *narrow* label needs the width floor too, which is
>   why the editor's "Save" carries a `minWidth` its longer-phrased sibling
>   states do not. This had been true of `ListRow` since it was written,
>   which put it under **Delete document, Sign out and both conflict-resolution
>   choices** — the decisions least forgiving of a missed tap. It is invisible in
>   a screenshot and uncatchable by the suite; test it by tapping the padding.
> - Icon-only controls go through **`IconButton`**, which keeps the small glyph
>   and pads *outside* it to the floor, rather than wrapping a bare
>   `MaterialSymbol` in a `Button` (the Home error-banner dismiss was a 13pt
>   cross). Where a hard frame would move the glyph — the checklist checkbox is
>   the adornment beside the first text line — grow the hit rect and give the growth
>   back with symmetric negative padding.
> - **`Avatar`/`AvatarGroup` now scale with Dynamic Type**, the last shipping
>   views with a bare `Font.system(size:)` and a fixed frame; the refresh's
>   typography sweep missed them, so they shrank against the names beside them at
>   large text sizes. `avatarGroupMetrics(size:scale:)` is the pure rule, and its
>   test pins the one thing that can go wrong: the diameter, the negative overlap
>   and the "+N" label must scale *together*.
> - The eleven **`DocsColor` wrappers with no call site** are gone, per the
>   standing convention that a hue consumed only by a style resolver stays
>   hex-only. The `DocsColorHex`/`DocsColorHexDark` palette is untouched — it is
>   the design system's colour definition, complete whether or not every entry is
>   currently spent.

> **Amended: 2026-08-05 (the save status took half the editor).**
> `maxHeight: .infinity` was the wrong half of the tap-target technique above
> for the editing save-status row, and the bug was very visible: the document
> title and first line of content sat mid-screen with the keyboard up.
>
> A flexible frame answers the **proposal**, clamped into the bounds you give it,
> and falls back to its child where the proposal is unspecified or a bound is
> missing — so an unbounded max means "all of it" as soon as an ancestor hands
> down a concrete height. Both halves matter here: in the height axis the drawer's
> label and the old save label were identically bounded (no min, infinite max), so
> only the proposal separates them.
> That is the real test, not "is an ancestor bounded". `editingSurface` **was** a
> `VStack(spacing: 0)` of the row and the canvas in a height-bounded container,
> so the Save/retry label answered 874pt to an 874pt proposal, the stack saw two
> greedy children and split the free height between them. (That structure is gone
> — the editing canvas is a bare `NativeTextView` and the status sits inside its
> `ScrollView` — but the lesson is about the container shape, not that call site.) `PagesTreeDrawer`
> keeps the same technique and is *not* greedy, because a scroll view proposes an
> unspecified height along its scroll axis, so its rows are ideal-sized — the
> distinction that tells the two call sites apart.
>
> **Amended: 2026-08-06.** That drawer row does still get its full 44pt tap
> shape under an unspecified proposal, and it is now measured rather than
> assumed. Given only a `minHeight:`, a flexible frame clamps an unspecified
> proposal *up to* that minimum and proposes **that** to its child, so the row
> hands 44pt inward and the fill-the-row label answers 44pt. The leaf rows had
> been read the other way twice — a leaf reserves the disclosure column with a
> 22pt `Color.clear` where a parent puts a 44pt button, which looks like it
> should shorten the label beside it — but the proposal arrives down the row,
> not across the `HStack`, so leaf and parent measure identically.
> `PagesTreeDrawerTests` pins that, and carries a negative control (the same row
> with the fill removed, which must measure short) because a measurement that
> cannot fail proves nothing.
>
> Measuring a label *inside* a row took three tries, which is worth writing down.
> `sizeThatFits` cannot see this class of defect at all: the row floors at 44pt
> whether or not the label fills it. A `GeometryReader` behind the
> `contentShape`'d label does see it, but reports `.zero` unless the hosted view
> is in a `UIWindow` and laid out. A hosted view's accessibility frames track the
> same bounds and can read the *real* drawer rather than a copy — that is how the
> shipping view was checked (every row 44.0pt; deleting the fill dropped every
> row, parents included, to 21.0pt) — but they are materialized only where an
> accessibility client is, so on the freshly erased simulator CI runs they come
> back empty and the whole suite goes red. The landed tests therefore measure the
> row's shape reproduced from the same tokens, and say so; keep the replica in
> step with `treeRow`.
>
> `SaveStatusIndicator` now floors each state itself
> (`minHeight: DocsSpacing.rowMinHeight`), which never claims a proposal and
> still grows with Dynamic Type. It is also the *bigger* target: the row pads 8pt
> below before its own 44pt floor, so a fill-the-row label only ever got 36pt at
> the row's floor — 44pt was reached only while the row was inflating. The three
> passive states carry the same floor so the canvas cannot resize as the status
> moves Save → Saving → Saved. That levelling is a **default-size** property: a
> floor only equalises states whose own text fits inside it, so a phrase that
> grows past 44pt is text-sized again — the right trade, since capping it would
> clip the text. `SaveStatusIndicatorTests` measures the hosted component at the
> width the row actually offers it (the screen less the row's gutters), against a
> full-screen proposal, a 10pt proposal and the largest accessibility size, in
> English through an isolated `LocalizationStore` — a width floor only binds while
> the label is narrower than the floor, which "Save" is and its translations need
> not be.

> **Revised: 2026-08-16 (one document, drawn once — the reading and editing
> surfaces made identical).** The editor renders the same `[EditorBlock]` twice,
> as SwiftUI `Text` while reading and as a UIKit `UITextView` while editing, and
> each surface carried its own copy of what a block looks like. The copies had
> drifted far enough that tapping a paragraph re-laid-out the whole page, which
> reads as *navigating somewhere* rather than as placing a caret: the body gutter
> was 22pt reading and 16pt editing (so every line re-wrapped and slid 6pt left),
> the inter-block gap was 12pt against 6pt (cumulative — a ten-block document
> pulled ~54pt up), the header's whole metadata row had no editing counterpart
> (~38pt more), the title lost its `-0.02em` tracking, a quote lost its sunken
> panel and its brand bar turned into a grey hairline, a prose `.unknown` block
> turned from 17pt body text into 15pt monospace in a panel, the checkbox shrank
> 20pt → 17pt, and a completed to-do lost its strikethrough. A second jump landed
> on the *first keystroke*, when the save-status strip materialised above the
> canvas and shoved the document down ~52pt.
>
> The fix is structural, not a round of matched constants — matched constants are
> what had drifted. **`EditorBlockStyle.swift`** in `Schrift/Features/Editor/` is now
> the one table both surfaces read:
>
> - `EditorBlockMetrics` — gutter (`DocsSpacing.gutter`, like every other screen
>   and like the editor's own chrome), inter-block gap, adornment gap, checkbox
>   size and its hit padding, quote/panel padding, divider padding, and the
>   header spacings. Each entry is a place the two surfaces disagreed.
> - `blockTextAppearance(for:text:)` → a `BlockTextAppearance` of raw tokens
>   (`TypographySpec`, `Font.Design?`, italic, struck-through, light/dark hex),
>   converted to `Font`/`Color` by the reading surface and to
>   `UIFont`/`UIColor` by `BlockTextAppearance.uiFont` — the same raw-value split the
>   design-system style resolvers use.
> - `editorBlockDecoration(_:)` — one `ViewModifier` for the quote bar and the
>   verbatim panel, so the `Text` and the `UITextView` cannot be decorated
>   differently. It varies **only padding/background/overlay values**, never
>   which view is decorated: a structural branch there would recreate the
>   `UITextView` and drop the keyboard on every block conversion.
> - `EditorBlockAdornment` — the bullet, the number and the checkbox. The
>   checkbox is a `Button` where a toggle closure is supplied, including both
>   production surfaces; reading has a separate text tap to enter editing.
>   positive/negative padding pairs grow the target and give every point back,
>   so callers without a toggle callback occupy exactly the same space. Horizontal
>   padding uses `checkboxHitPadding`; vertical padding is half `blockSpacing`.
>   Larger vertical targets overlapped, and rendered UI taps near a row boundary
>   could toggle the next item. Capping growth makes adjacent targets meet
>   without overlap, at the row pitch (41pt default / 75pt Accessibility 3 on
>   iOS 26.5). Horizontal target overlap with the text column belongs to the text
>   view. A 44pt vertical target would require taller rows shared with reading.
>   `SchriftChecklistUITests/ChecklistHitTests` taps the actual editing rows at
>   horizontal target edges and adjacent-row boundaries at both sizes, asserting
>   that only the intended item changes. Measure font boxes and real taps
>   rather than deriving a target from the symbol's nominal point size.
>   Checklist rows align the checkbox's actual glyph bounds with the first
>   text line's capital-height center. Top-aligning their different font boxes
>   placed the editing checkbox 4pt below that center at the default size and
>   9.2pt below it at Accessibility 3 (iOS 26.5); reading was 2pt/3pt below.
>   `EditorChecklistAlignment` uses the reading text's first baseline and the
>   editing font's ascender, with each font's own cap height. The glyph keeps
>   its natural footprint and padded target without a fixed 44pt layout box. The real-view pixel
>   matrix in `ChecklistPresentationTests` measures checked/unchecked and
>   single/wrapped rows at both sizes; equal-height tests alone cannot detect
>   this defect. Completed-item strikethrough still comes from the existing
>   block-wide attributes, verified through toggling, typing at the end, inline
>   formatting, and reading/editing transitions without replacing that path.
>   On iOS 27 (24A434), the same isolated-row fixture exposed automatic
>   `UITextView` scroll-edge blur despite `isScrollEnabled = false`. The
>   checkbox bounds stayed unchanged, but blurred text ink yielded five
>   alignment failures; one wrapped case detected the second line as the first
>   (an apparent 21pt offset). A delayed capture retained the blur. The normal
>   dense checklist in its outer scroll view was already sharp, so these
>   failures do not demonstrate displaced checkboxes in the document screen.
>   The native editor has no per-row text view — the whole document is one
>   `NativeTextView`, the sole vertical scroll view — so a row never owns
>   scrolling and the document's outer scroll effects stay enabled.
>   With that ownership explicit, the isolated iOS 27 rendering matches iOS
>   26.5: maximum first-line center error 0.33pt, with the original 1pt
>   tolerance. The pixel matrix also checks complete capital-glyph ink height
>   on every line and matches visible editing lines to TextKit's line count,
>   so partial blur or an entirely obscured first line cannot silently pass.
> - `EditorDocumentHeader` — the title and the reach/status/presence row, drawn
>   by **both** surfaces. The title is a `TextField` while editing and a `Text`
>   while reading, same font and tracking either way, and an untitled document
>   now shows the same "Untitled" placeholder on both (it used to render an empty
>   line while reading and a placeholder while editing). The editing field uses
>   a vertical axis so long titles wrap, including at accessibility text sizes.
>   A newly created document enters editing after content initialization and
>   focuses/selects its title once; selection does not clear or save the default
>   title. Ordinary opens start reading. Focus is consumed by the rendered field,
>   so rerenders, refreshes, and returning to the screen never reclaim the caret.
>   On the Mac the header opens with `space2XL` of air, draws a leading emoji as
>   a 48pt page icon above the title (the field edits the title without it and
>   rejoins it on save), and states reach and sync as one `footnote`
>   `textSecondary` line — the reach part a button that opens Share, no capsule.
>   The phone keeps the inline emoji and the `LinkReachPill` row.
>
> Three consequences worth stating plainly:
>
> - **The save status moved into that shared header's status slot**, replacing
>   the strip pinned above the canvas. `saveStatusDisplay` and its precedence are
>   untouched — a recorded conflict still refuses to claim a sync or offer a
>   retry that would only re-park — and `.none` now falls through to the reading
>   sync caption rather than collapsing, so the slot never changes height under
>   the user mid-keystroke. The trade: the status scrolls with the document
>   instead of staying pinned. Nothing becomes unreachable — the toolbar keeps
>   **Done**, which flushes exactly as tapping **Save** does.
> - **The checkbox is 24pt**, larger than either surface drew it, and its state
>   is finally spoken: the glyph is a Private-Use-Area character and so is
>   `accessibilityHidden`, and a strikethrough is not spoken, so a checklist read
>   aloud gave no clue which items were done. The reading row carries an
>   `accessibilityValue` of the *state* ("Done" / "Not done"), distinct from the
>   editing checkbox's *action* label ("Mark as done"). It is set on the `Text`
>   rather than by collapsing the row with
>   `.accessibilityElement(children: .combine)` — the conventional way to give a
>   row a value, but one that flattens the element tree, and that `Text` can hold
>   inline links VoiceOver reaches through the Links rotor. Whether combining
>   really would drop them is not something this repo can assert (it runs no
>   VoiceOver tests), and between two options that both add the announcement, the
>   one that cannot take anything away is the right bet.
> - **Scroll position survives the swap.** The two surfaces are different
>   `ScrollView`s, so the offset used to be discarded: tapping a paragraph three
>   screens down opened the editor at the very top. Both canvases now name their
>   rows with `EditorScrollTarget` under a `.scrollTargetLayout()` and share one
>   `.scrollPosition(id:anchor: .top)` binding.
>   *(Superseded 2026-08-17: the `.scrollPosition(id:)` mechanism described here
>   never worked — see the amendment at the end of this file for what replaced it
>   and why. The perf rationale is also narrower than stated: the
>   per-block re-parse it warns of was **measured and does not occur** — a probe
>   counting `markdownInlineText` calls recorded none across a scroll, because
>   `MarkdownBlockView`'s inputs are all `Equatable` and SwiftUI skips its body.)*
>
> `EditorSurfaceParityTests` pins what a shared table cannot guarantee by
> itself — that the SwiftUI and UIKit conversions of one appearance land on the
> same font (weight read from the descriptor, since UIKit flags `.semibold` as
> `.traitBold`) and the same colour, that a completed to-do is struck through
> over the *whole buffer* on both surfaces, that the checkbox's hit padding nets
> out, and that the decoration adds exactly the metrics it claims. Every
> measurement carries a negative control, and the three fixes it exists to guard
> were mutation-checked: reverting each one reds exactly the intended tests.
>
> **One residual is accepted and bounded rather than closed.** A SwiftUI `Text`
> carries a little more leading than the same font in a `UITextView` with
> `lineFragmentPadding` and `textContainerInset` zeroed — ~3.7pt at body 17,
> ~7.3pt at title1 28, per wrapped line — so a paragraph is a hair shorter while
> editing. Single-line *adorned* rows are equal because the SwiftUI adornment
> sets their height on both sides; wrapped rows can still accumulate the text
> leading residual. First-line checklist alignment has its own rendering test.
> The parity test bounds the height residual
> at `0.35 × font size × line count` with a hard `delta >= 0` on the other side,
> which is what catches the two historical per-row offenders (a quote's missing
> panel padding, ~20pt on one 17pt line; a verbatim panel around every
> `.unknown`, ~15pt the other way). Closing it would mean reverse-engineering
> SwiftUI's internal line metrics into the text container's insets.
>
> **Presence has one home.** The Options button's editing-only count badge
> existed because the editing surface had no `PresenceBar`; the shared header
> gives it one in both modes, so the badge became a second copy of the same fact
> one row above it and is gone. `presentedPeerCount` — renamed from `presenceBadgeCount`, since the badge it was named for is gone — and its tests survive as
> the one rule for whether peer state is fresh enough to show at all, now applied
> on **both** surfaces: before, only the badge honoured it and the reading
> surface drew its avatars offline, where they are whatever the socket last said.

> **Amended: 2026-08-17 (the scroll handoff, disproved twice on a device before
> it worked).** The reading ↔ editing scroll restore shipped in the revision
> above as `.scrollPosition(id:anchor:)` over a shared `EditorScrollTarget`. On a
> device it did nothing at all — the editor still opened at the top of the
> document — and the two later attempts each failed differently. Recorded because
> every one of them looked right in review:
>
> 1. `.scrollPosition(id:)` reports the id the scroll view is **aligned** to.
>    Free-scrolling content (no `.scrollTargetBehavior(.viewAligned)`, which
>    would make a document snap) is almost never aligned to an item, so the
>    binding stayed nil and the handoff silently did nothing. The offset is the
>    honest unit for a freely scrolling surface — and it only *means* anything
>    because this change made both canvases lay out the same.
> 2. Tracking that offset continuously fails too: a `ScrollView` being torn down
>    reports a **final geometry of zero**, overwriting the anchor with "the top"
>    at precisely the moment it is read. Snapshot at the swap instead.
> 3. Restoring into the editing canvas under-scrolls by ~108pt, because it is a
>    `LazyVStack` — at `onAppear` one screenful exists and the scroll clamps to
>    it. A bounded re-apply over a few runloop turns lets each pass realize the
>    rows the last one scrolled past.
>
> Residual after all three: ~37pt on a two-screen document, which is the
> cumulative line-box drift already documented, not a fourth bug. **None of this
> is reachable by the test suite** — it took a build, a real document and a
> screenshot at a fixed coordinate to find each one.
>
> **PR15 native shell, checklist controls, and VoiceOver parity:** `NativeDocumentShellView`
> shares `EditorLoadingPlaceholder`, `EditorBannerStack`, `EditorDocumentHeader` (title +
> reach + `SaveStatusIndicator`/`EditorSyncCaptionLabel` + `PresenceBar`; the Mac draws the
> reach as a quiet button and the phone as `LinkReachPill`),
> `PagesTreeDrawer` + edge pan, `OutlinePresentationGate` / `OutlineHeldNavigation`,
> `ConflictSheetView`, and `subpagesSection` across `.loading`, `.native`, and
> `.preservedUnavailable` routes. To preserve TextKit 2 viewport virtualization, `NativeTextView`
> remains the sole vertical `UIScrollView`, hosting `EditorDocumentHeader` + Reading-mode
> `ChecklistReadingControls` in `headerAccessoryView` (`contentInset.top`) and `subpagesSection`
> in `footerAccessoryView` (`contentInset.bottom`). In Reading mode, `NativeTextSurface` hides
> completed checklist items and deeper descendants presentation-only (450 ms `ChecklistSettlingStore`
> grace period, 0 ms under Reduce Motion), restores scroll to the next surviving visible block, and
> shows the localized all-hidden empty state with "Show completed" and VoiceOver reveal focus.
> `NativeEditorView` attaches the localized `BackToTop` custom accessibility action when
> `offersBackToTop` is true, and `NativeTextView.orderAuxiliarySubviews()` orders header,
> visible `NativeBlockControls`, visible `NativeAttachmentView`s, footer, `NativeCursorOverlay`
> (hidden when no peers are visible), and `NativeInlineChipAccessibilityOverlay` top-to-bottom
> while keeping TextKit's text element and `headingRotor` intact.

> **Revised: 2026-12-11 (page text in Charter).** Document content — the title,
> headings, prose, lists, quotes, tables, columns and cards, on both the reading
> and editing surfaces — is drawn in **Charter**, which ships with iOS and macOS.
> The app's own chrome (sidebar, toolbars, Settings, sheets) stays SF Pro through
> `DocsFont`. `DocsDocumentFont` resolves the face in one place: a
> `UIFontDescriptor` for the `Charter` family with the token's weight and italic
> traits, so bold and italic runs pick `Charter-Bold` / `Charter-Italic` /
> `Charter-BoldItalic` rather than a synthesised slant, and with Bold Text on
> (`legibilityWeight == .bold`) every document face steps one weight heavier
> (`Charter-Roman` → `Charter-Bold`, headings and bold runs → `Charter-Black`,
> italic → `Charter-BoldItalic`, bold italic → `Charter-BlackItalic`, monospaced
> regular → semibold and bold → heavy, falling back to bold when a face is
> missing). Sizes are unchanged —
> the same `spec.size`, `UIFontMetrics` scaling and Mac ×1.15 step — and code and
> inline code stay on the system monospaced face. If the family is unavailable at
> runtime the helper falls back to the system font, so a missing Charter never
> breaks the page. `DocsTypographySpecTests` pins the family, the bold/italic
> and Bold Text faces, the monospaced code face and the unchanged sizes.

> **Revised: 2026-12-12 (reading rhythm).** Page text gets more breathing room on
> both the native editor and the read-only page across iPhone, iPad and Mac,
> driven from one set of tokens in `EditorBlockMetrics` (`EditorBlockStyle.swift`):
> body prose (paragraphs, list items, quotes and callouts) uses
> `bodyLineHeightMultiple` (`1.4` — 24pt at iOS 17pt, 28pt at Mac 20pt, scaling
> with Dynamic Type), headings use `headingLineHeightMultiple` (`1.2`, floored at
> `font.lineHeight` so Charter never clips), and code blocks keep their natural
> line height. Headings take more space above than below: H1 40pt (`spaceXL`),
> H2 32pt (`spaceLG`), H3+ 24pt (`spaceMD`) above (0pt at index 0 under
> `headerToBodySpacing`), and 8pt (`spaceXS`) below. Paragraphs keep 12pt
> (`spaceSM`), while consecutive list items tighten to 4pt (`space3xs`) inside a
> run and return to 12pt before and after it; `checkboxVerticalHitPadding`
> keeps the checkbox target at that row pitch. Both surfaces add the extra as line
> spacing (`EditorBlockMetrics.leading`), so they draw the same line pitch and
> inter-block gaps. `ReadingRhythmTests` pins the tokens, projection attributes,
> surface agreement and caret/selection hit-testing.

> **Revised: 2026-12-20 (find marks its match, the drawer clears the toolbar,
> Undo/Redo on iPhone and iPad, Table in the slash menu, the Mac's slash menu at
> the caret).**
>
> - **Find marks every visible match and highlights the current one stronger.** The "In this document"
>   sheet's find counts and steps per occurrence (cards stay one match), scrolls to the match's own
>   line in a long block, and tints every match inside the viewport (`NativeFindHighlightView`, over
>   the text, under the collaborators' carets) with translucent `brandFill` while marking the
>   current match stronger with a `brandFill` outline. The tints are **temporary**:
>   they clear when find closes and when the text they mark is edited, and every
>   change of the query and every step re-tints — including a match inside a folded
>   toggle, which the jump unfolds before the tint lands. A match beside an inline
>   chip is mapped onto the characters the surface shows, where the chip is one
>   character and find reads it spelled out. It is painted, never an attribute on
>   the text, so no style, patch or composition can leave it behind and nothing
>   reaches the document. On the Mac and the iPad, Return in the find field steps to the next
>   match (the field keeps focus, so a second Return steps again); on the Mac the Edit menu
>   carries **Next match** (⌘G) and **Previous match** (⇧⌘G) — present
>   only while the sheet is up, so ⌘G keeps its system meaning elsewhere.
> - **The Pages drawer and its scrim start below the toolbar.** The drawer keeps
>   the navigation bar intact above it instead of running up behind it, which had
>   cut the Share button in half. It is laid out inside every safe area, so
>   the footer stays above the home indicator, landscape content clear of the notch
>   and the rows above the keyboard. The panel's colour and the shade still reach the
>   sides and the bottom (`pagesDrawerBleedEdges`).
> - **Undo and Redo are on the format bar, or the iPad's navigation bar.** Those screens have
>   no menu bar and no ⌘Z, and a block or a table row goes in one command, so both
>   buttons sit fixed in their own capsule while the rest of the bar scrolls, enabled from the editor's own
>   history (`NativeUndoManager`, the same two flags UIKit's undo route reads) and
>   dimmed to 40% when there is nothing to step. Their labels are the bar's usual
>   icon-only `editor.format.undo` / `editor.format.redo`. No **redo** glyph exists
>   in the bundled subset, so it is the undo arrow mirrored — the same licence the
>   bar already takes with the turned-over `expand_more` chevron. On a regular-width
>   iPad the pair moves up beside Done in the navigation bar, where the page has room
>   and the bar is a reach away, and the column editor's own navigation bar carries it
>   too; iPhone and a compact-width iPad keep them in the bar. The Mac keeps its Edit
>   menu and adds nothing (`nativeHistorySurfaces`).
> - **Dragging the page down lowers the keyboard**, as in Notes; editing goes on, and a tap in
>   the text brings the keyboard back (`keyboardDismissMode` on `NativeTextView`).
> - **The page ends quietly.** A page with no subpages shows only an **Add a subpage** line in
>   `textSecondary`, with no rule, heading or empty text, and nothing where it may not add one; a
>   page with some keeps the ruled section and its brand button. While the page is being edited
>   nothing about subpages is drawn under the text.
> - **Dragging the page down lowers the keyboard**, as in Notes; editing goes on, and a tap in
>   the text brings the keyboard back (`keyboardDismissMode` on `NativeTextView`).
> - **Table is a slash item.** The web's Table entry inserts a small table — three
>   columns, two rows, the first a header row — that the existing table editor opens
>   by tapping it. It replaces the emptied "/query" paragraph in place (its id kept)
>   or follows it, with an empty paragraph below when nothing else takes text, so the
>   caret lands below the table. It writes through the engine's journal like every
>   other edit: it syncs and undoes as one step. The bundled icon subset has no grid
>   glyph, so the row borrows the two-pane `content_copy` the Columns items use — the
>   label carries the meaning until the font is re-subsetted.
> - **On the Mac the slash menu opens at the caret.** Docked above the keyboard it sat
>   at the far bottom of the window, unrelated to the line being typed; there it is now
>   a 280pt popover beside the caret (`NativeSlashMenuAnchor`: below the line when it
>   fits, above it otherwise, clamped inside the canvas). The caret is read in the
>   canvas's visible coordinates — `caretRect(for:)` answers in the text view's content
>   space — and again on every layout pass while the menu is open, so scrolling moves it
>   with the caret. With no caret rect to anchor to it falls back to the docked position.
>   iPhone and iPad are unchanged.

> **Revised (media captions, card widths and alignment, a failed upload's tap, the Mac's
> Format menu, ⌘N on iPad).**
>
> - **A caption is shown where the web shows it.** The media inspector's caption used to be
>   stored and never drawn. An image now carries it as one line of `footnote` text
>   (`textTertiary`, truncated) under the picture, inside the same card and counted in its
>   height; a file, audio, PDF or hidden-preview card shows it as its subtitle in place of the
>   kind's name, and a video shows it in the pill over its picture — **only when there is one**,
>   so a video with no caption no longer wears its file name as if it were a caption. VoiceOver
>   is unchanged: "Image: <caption or name>", "Video: <caption or name>", "File: <name>", each
>   said once. A table card, a column card, a math or diagram source card and a preserved card
>   are untouched.
> - **A resized picture is its own width.** With `previewWidth` set, an image or video card was
>   still drawn at the column's width, so the inspector's Alignment moved nothing. The card is
>   now the picture's width (never past the column), which lets the block's alignment place it,
>   and with it the "..." options button on its trailing corner and the card's whole tap area.
>   An image's caption line and the video's pill follow the same width.
> - **"Upload failed" opens the inspector.** Tapping a card whose upload failed used to open the
>   local file the upload never landed. It now opens the block's inspector, where **Retry upload**
>   and **Discard upload** are, in Reading as well as Editing; a card with no failure behaves as
>   before (the player, QuickLook, or the inspector when there is nothing to show).
> - **Closing the link sheet gives the keyboard back.** Over the document, a column or a
>   table cell it returns focus to that text view's
>   caret when it is still editable, from the sheet's own `onDismiss` — never inside a SwiftUI
>   update, which freezes the app on iPad.
> - **iPad's ⌘N no longer needs the New document button on screen.** It is carried by a hidden
>   zero-size control (`PageShortcut`, the same pattern as the Find shortcut) on the
>   Documents tab's split view and compact stack, and never on the Mac, whose File menu owns ⌘N.
>   ⌘R (`ReloadShortcut`) reloads the list on screen the same way.
> - **The Mac's Format menu follows what is on screen.** It was enabled while a Share sheet, the
>   Pages drawer or a delete alert covered the page, and while the page's own link sheet, media
>   inspector, outline or source editor did. It now disables for both, and for those of an open
>   column editor, while staying enabled in a column's or a table cell's text.
