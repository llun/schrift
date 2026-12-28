import SwiftUI

/// Reference metrics for the swipe. A caseless enum of `static let`, like `ShareSheetLayout`.
///
/// Every number here is a *feel* constant: the tests below pin the shape of each mapping,
/// not that these values are the right ones. Tune them on a device, not in the suite.
enum SwipeRevealMetrics {
    /// How far a finger travels before the row commits to an axis. Too small and a scroll
    /// flickers the strip; too large and the swipe feels dead.
    static let slop: CGFloat = 10
    /// How much more horizontal than vertical a drag must be to count as a swipe.
    static let dominanceRatio: CGFloat = 1.5
    /// Per-action width at the Large content size, before `@ScaledMetric` and the cap.
    static let actionButtonBaseWidth: CGFloat = 72
    /// How much of a drag past the strip's end still moves the row.
    static let rubberBandFactor: CGFloat = 0.25
    /// Share of the strip that must be revealed for a release to settle open.
    static let openThresholdRatio: CGFloat = 0.5
    /// How far back past the open threshold a drag must return before the haptic re-arms, in
    /// points. Without this band a finger resting on the threshold would buzz on every
    /// one-point wobble. A feel constant like the rest of this enum.
    static let thresholdHysteresis: CGFloat = 6
    /// The strip may never cover more than this share of the row, or at accessibility text
    /// sizes the title it is attached to disappears entirely.
    static let maxStripFraction: CGFloat = 0.6
    /// The deceleration rate the flick projection uses, per millisecond — UIKit's **fast**
    /// rate (the number `UIScrollView.DecelerationRate.fast` carries), spelled out so
    /// `swipeFlickProjection` stays a pure, isolation-free value function.
    ///
    /// A *feel* constant like the rest of this enum, and one to tune on a device. The **normal**
    /// scroll rate (0.998) projects roughly half a second of further travel, which is right for
    /// throwing a long list and far too eager for a 144pt strip: it clears the 72pt open
    /// threshold on velocity alone at ~145 pt/s, so a row would settle open on almost any
    /// release that was still drifting. The fast rate projects ~0.1s, which asks for a real
    /// flick (~700 pt/s from a standing start).
    static let decelerationRate: CGFloat = 0.99
}

/// What a drag session turned out to be, decided **once** past the slop and then frozen for
/// the session. A mid-gesture re-decision is what makes a hand-rolled swipe feel like it is
/// fighting the list.
enum SwipeDragAxis: Equatable {
    case undecided
    case horizontal
    case vertical
}

enum SwipeRevealSettle: Equatable {
    case open
    case closed
}

enum SwipeActionRole: Equatable {
    case neutral
    case brand
    case destructive
}

struct SwipeActionStyleHex: Equatable {
    let backgroundLightHex: UInt32
    let backgroundDarkHex: UInt32
    let foregroundLightHex: UInt32
    let foregroundDarkHex: UInt32
}

enum SwipeActionStyleResolver {
    static func style(role: SwipeActionRole, theme: AppTheme = .white) -> SwipeActionStyleHex {
        let light = DocsPalette(theme: theme, isDark: false)
        let dark = DocsPalette(theme: theme, isDark: true)
        switch role {
        case .neutral:
            return SwipeActionStyleHex(
                backgroundLightHex: light.surfaceMuted, backgroundDarkHex: dark.surfaceMuted,
                foregroundLightHex: light.textSecondary, foregroundDarkHex: dark.textSecondary)
        case .brand:
            return SwipeActionStyleHex(
                backgroundLightHex: light.brandFill, backgroundDarkHex: dark.brandFill,
                foregroundLightHex: light.textOnFill, foregroundDarkHex: dark.textOnFill)
        case .destructive:
            // The dark half deliberately does **not** pair `danger` with white.
            // `dark.danger` is a light salmon — the fill has to lift off a
            // near-black page — so white on it reads at ~2.3:1. Dark inverts the pairing
            // instead: the same salmon with the page's own near-black as ink, ~8:1.
            // See `SwipeActionStyleResolverTests` for the full reasoning.
            return SwipeActionStyleHex(
                backgroundLightHex: light.danger, backgroundDarkHex: dark.danger,
                foregroundLightHex: light.textOnFill, foregroundDarkHex: dark.surfacePage)
        }
    }
}

// MARK: - Pure geometry

/// Which axis a drag belongs to.
///
/// An ambiguous diagonal resolves **vertical**: the tie goes to the enclosing scroll view,
/// because a drag only marginally more sideways than not is someone scrolling with a
/// crooked thumb, and claiming it makes the list feel like it fights back.
func swipeDragAxis(
    translation: CGSize,
    slop: CGFloat = SwipeRevealMetrics.slop,
    dominanceRatio: CGFloat = SwipeRevealMetrics.dominanceRatio
) -> SwipeDragAxis {
    let dx = abs(translation.width)
    let dy = abs(translation.height)
    guard max(dx, dy) >= slop else { return .undecided }
    return dx > dy * dominanceRatio ? .horizontal : .vertical
}

/// The content's x-offset during a live drag, in the reveal direction (already sign-corrected
/// by the caller, so negative always means "revealing").
///
/// Travel past the strip's end is rubber-banded rather than clamped flat — a hard stop reads
/// as a bug — while travel in the leading direction is refused outright, there being no
/// leading actions.
func swipeRevealOffset(
    translation: CGFloat,
    startingOffset: CGFloat,
    stripWidth: CGFloat,
    rubberBandFactor: CGFloat = SwipeRevealMetrics.rubberBandFactor
) -> CGFloat {
    guard stripWidth > 0 else { return 0 }
    let raw = startingOffset + translation
    if raw >= 0 { return 0 }
    guard raw < -stripWidth else { return raw }
    return -stripWidth - (-stripWidth - raw) * rubberBandFactor
}

/// Where the row lands when the finger lifts.
///
/// Judged on the **flick-projected** offset, not the live one. With no velocity
/// `swipeGestureEndTranslation` equals the live translation, so a slow drag is decided by
/// where the finger actually stopped; with velocity it runs ahead, which is what turns a short
/// fast flick into an open and a long drag thrown back into a close. Feeding the projection
/// through `swipeRevealOffset` first is what keeps the threshold comparison in the same
/// (rubber-banded, clamped) space as the live offset.
///
/// How far ahead it runs is `SwipeRevealMetrics.decelerationRate`'s business, and tuning this
/// threshold without reading that constant will give the wrong answer.
func swipeRevealSettle(
    predictedEndOffset: CGFloat,
    stripWidth: CGFloat,
    openThresholdRatio: CGFloat = SwipeRevealMetrics.openThresholdRatio
) -> SwipeRevealSettle {
    guard stripWidth > 0 else { return .closed }
    return abs(predictedEndOffset) >= stripWidth * openThresholdRatio ? .open : .closed
}

/// The outcome of re-judging a live drag against the open threshold.
struct SwipeRevealThresholdUpdate: Equatable {
    /// Whether the drag is now past the threshold — the state to carry into the next move.
    let isPast: Bool
    /// Whether this move crossed it, in either direction. The haptic's one trigger.
    let crossed: Bool
}

/// Decides, for one move of a live drag, whether the row has just crossed the point past which
/// releasing would settle it open (`swipeRevealSettle`'s threshold) — so the row can tick once
/// per crossing, and again each time the finger comes back across.
///
/// Judged on the live, rubber-banded `offset` (negative in the reveal direction, already
/// sign-corrected), in the same space `swipeRevealSettle` compares, so the tick and the
/// outcome cannot disagree about where the line is. (A release's flick projection can still
/// settle a row that never ticked; the tick marks the finger's position, not the velocity.)
///
/// **Re-arming has a band.** Going past happens at the threshold; coming back requires
/// `hysteresis` points of travel below it, so a finger hovering on the line does not stutter.
/// With no strip there is nothing to cross.
func swipeRevealThresholdUpdate(
    wasPast: Bool,
    offset: CGFloat,
    stripWidth: CGFloat,
    openThresholdRatio: CGFloat = SwipeRevealMetrics.openThresholdRatio,
    hysteresis: CGFloat = SwipeRevealMetrics.thresholdHysteresis
) -> SwipeRevealThresholdUpdate {
    guard stripWidth > 0 else { return SwipeRevealThresholdUpdate(isPast: false, crossed: false) }
    let distance = abs(offset)
    let threshold = stripWidth * openThresholdRatio
    let isPast = wasPast ? distance > threshold - hysteresis : distance >= threshold
    return SwipeRevealThresholdUpdate(isPast: isPast, crossed: isPast != wasPast)
}

/// Per-action button width: the Dynamic-Type-scaled base, capped so the whole strip never
/// swallows the row, and floored at the 44pt tap target.
///
/// **The floor beats the cap.** A narrow row with several actions computes sub-44pt buttons,
/// and a tap target under 44pt is not a trade this app makes — a slightly over-wide strip is.
///
/// `rowWidth == 0` means the geometry callback has not landed yet; falling through to a
/// zero-width strip there would leave the actions invisible on the very first swipe.
func swipeActionButtonWidth(
    actionCount: Int,
    scaledBase: CGFloat,
    rowWidth: CGFloat,
    maxStripFraction: CGFloat = SwipeRevealMetrics.maxStripFraction,
    minimum: CGFloat = DocsSpacing.rowMinHeight
) -> CGFloat {
    guard actionCount > 0 else { return 0 }
    guard rowWidth > 0 else { return scaledBase }
    let cap = rowWidth * maxStripFraction / CGFloat(actionCount)
    return max(minimum, min(scaledBase, cap))
}

func swipeActionStripWidth(actionCount: Int, buttonWidth: CGFloat) -> CGFloat {
    CGFloat(actionCount) * buttonWidth
}

/// `.offset(x:)` is **not** mirrored by SwiftUI, so without this the strip opens off the
/// wrong edge under an RTL locale.
func swipeRevealDirectionSign(_ layoutDirection: LayoutDirection) -> CGFloat {
    layoutDirection == .rightToLeft ? -1 : 1
}

/// Whether an action button shows its caption under the glyph.
///
/// The sibling of `rowUsesStackedLayout(_:)`: at accessibility sizes a caption inside a
/// scaled box wraps to truncated lines, so the glyph stands alone. Safe precisely because
/// the accessibility action name carries the wording unconditionally.
func swipeActionShowsCaption(_ dynamicTypeSize: DynamicTypeSize) -> Bool {
    !dynamicTypeSize.isAccessibilitySize
}

// MARK: - Cross-row state

/// Which row is open, and which (if any) is being dragged right now.
///
/// Both facts are list-wide, so the *container* holds one of these in `@State` and hands a
/// `Binding` to each row: opening row B must close row A, and the close-on-scroll rule must
/// not fire during a swipe that happens to nudge the scroll view.
struct SwipeRevealState<ID: Hashable>: Equatable {
    var openRowID: ID?
    var draggingRowID: ID?

    init(openRowID: ID? = nil, draggingRowID: ID? = nil) {
        self.openRowID = openRowID
        self.draggingRowID = draggingRowID
    }

    var isDragging: Bool { draggingRowID != nil }
}

/// Claiming the row is what closes every sibling — one assignment, no broadcast.
func swipeRevealBeginningDrag<ID: Hashable>(_ state: SwipeRevealState<ID>, rowID: ID) -> SwipeRevealState<ID> {
    SwipeRevealState(openRowID: rowID, draggingRowID: rowID)
}

func swipeRevealSettling<ID: Hashable>(
    _ state: SwipeRevealState<ID>, rowID: ID, settle: SwipeRevealSettle
) -> SwipeRevealState<ID> {
    var next = state
    next.draggingRowID = nil
    switch settle {
    case .open:
        next.openRowID = rowID
    case .closed:
        // Only if this row is the one that is open — settling a stale row must not close
        // whatever currently is.
        if state.openRowID == rowID { next.openRowID = nil }
    }
    return next
}

/// A scroll interaction closes any open row — **unless a drag is in flight**.
///
/// That guard is the whole reason `draggingRowID` exists: the swipe and the scroll view's pan
/// run simultaneously **by design** — `SwipeRevealGesture.Coordinator` says so at the UIKit
/// level, which is the half of the fix that keeps the list scrolling — so a swipe routinely
/// reports a scroll interaction while the finger is still down. Without it the strip would
/// close the instant you swiped. (The delegate *could* make the scroll view yield instead,
/// with `shouldBeRequiredToFailBy`. It deliberately does not: the bias belongs to the list.)
func swipeRevealAfterScrollInteraction<ID: Hashable>(_ state: SwipeRevealState<ID>) -> SwipeRevealState<ID> {
    guard !state.isDragging else { return state }
    var next = state
    next.openRowID = nil
    return next
}

// MARK: - Action model

/// One revealed action.
///
/// `label` is the **already-localized** phrase, resolved by the caller from
/// `LocalizationStore` — the same contract `docRowAccessibilityLabel` uses. This component
/// owns branching and layout, never a translation lookup.
struct SwipeRevealAction: Identifiable {
    let id: String
    let icon: MaterialIcon
    let label: String
    var role: SwipeActionRole = .neutral
    /// In the row's menu and VoiceOver's actions, but not in the swipe strip.
    var isMenuOnly = false
    let handler: () -> Void

    init(
        id: String, icon: MaterialIcon, label: String, role: SwipeActionRole = .neutral, isMenuOnly: Bool = false,
        handler: @escaping () -> Void
    ) {
        self.id = id
        self.icon = icon
        self.label = label
        self.role = role
        self.isMenuOnly = isMenuOnly
        self.handler = handler
    }
}

// MARK: - The row

/// Wraps a row and reveals a trailing action strip on a leftward drag.
///
/// Deliberately **not** named `SwipeActionsRow`: it cannot match `.swipeActions`' semantics
/// (no full-swipe commit, no automatic VoiceOver exposure, no edit-mode integration), and
/// borrowing the system name would invite a future reader to assume parity. It exists at all
/// because the app has no SwiftUI `List` — every document list is a `ScrollView` + `VStack`,
/// which is what gives the app its flat, boxless rows, and `.swipeActions` silently no-ops
/// outside a `List`.
///
/// **Trailing edge only.** A leading (rightward) swipe would fight the system's interactive
/// pop gesture on every `NavigationStack` screen.
///
/// **The drag is a UIKit recognizer, not a SwiftUI `DragGesture`** — see
/// `SwipeRevealPanGestureRecognizer` for why. The short version: a `DragGesture` is recognized
/// for vertical drags too and only discards them *downstream*, by which point the enclosing
/// `ScrollView` has already lost the touch. On Home, where rows cover the whole viewport, that
/// left the list unable to scroll at all.
///
/// **Wrap tap-gesture rows, not `Button` rows.** `DocRow`'s
/// `.contentShape(Rectangle()).onTapGesture` composes cleanly with a simultaneous drag (a
/// 10pt drag never satisfies a tap). A `Button`'s own gesture begins tracking on touch-down
/// and can still fire on touch-up *after* a swipe, and there is no declarative way to cancel
/// it from here — so convert such a row to the tap-gesture model before wrapping it.
struct SwipeRevealRow<ID: Hashable, Content: View>: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.docsCanvasRole) private var canvasRole
    let id: ID
    @Binding var state: SwipeRevealState<ID>
    let actions: [SwipeRevealAction]
    /// The composed label VoiceOver reads for the whole row. **Required, not derived**: this
    /// wrapper collapses with `children: .ignore`, which discards whatever the content
    /// composed, so the caller hands the same string to both.
    let accessibilityLabel: String
    /// The row's default VoiceOver action — the same thing a sighted tap does. Required for
    /// the same reason: `.ignore` discarded the content's own activation.
    let onActivate: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ScaledMetric(relativeTo: .body) private var scaledButtonBase: CGFloat =
        SwipeRevealMetrics.actionButtonBaseWidth

    private var stripActions: [SwipeRevealAction] { actions.filter { !$0.isMenuOnly } }

    @State private var rowWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    /// Where the content sat when this drag began, so a drag starting on an already-open row
    /// continues from the strip edge instead of snapping to zero.
    @State private var dragStartOffset: CGFloat = 0
    /// Whether the live drag currently sits past the open threshold. Not the haptic's trigger —
    /// it is reset at the end of a drag, and that reset must stay silent.
    @State private var isPastThreshold = false
    /// Bumped once per crossing of the threshold, in either direction; the light haptic's
    /// trigger. A counter rather than the flag itself so the silent resets above cannot fire it.
    @State private var thresholdCrossings = 0

    private var isOpen: Bool { state.openRowID == id }
    /// Read off the *list-wide* state rather than a second per-row flag — claiming the row is
    /// the same assignment that closes every sibling, so there is nothing a second flag could
    /// say that this does not.
    ///
    /// Not a promise that the drag is horizontal: a near-diagonal can begin the pan before the
    /// axis gate refuses it (see `SwipeRevealGesture.onBegan`), in which case the claim is
    /// handed back a move later through `onCancelled`.
    private var isDragging: Bool { state.draggingRowID == id }
    private var directionSign: CGFloat { swipeRevealDirectionSign(layoutDirection) }
    private var buttonWidth: CGFloat {
        swipeActionButtonWidth(actionCount: stripActions.count, scaledBase: scaledButtonBase, rowWidth: rowWidth)
    }
    private var stripWidth: CGFloat {
        swipeActionStripWidth(actionCount: stripActions.count, buttonWidth: buttonWidth)
    }

    var body: some View {
        // **The content alone sizes the row; the strip is a `background` of it.**
        //
        // Not a `ZStack` sibling. The strip's buttons are `maxHeight: .infinity` so they fill
        // the row's height, and a flexible frame answers the proposal it is given — inside a
        // `ZStack` that made the strip a *greedy sibling*, so the stack took the whole
        // proposed height and a document row measured 874pt instead of 58pt. A background is
        // proposed the size of the view it decorates, so the same `.infinity` clamps to the
        // row and contributes nothing back. Same lesson as `SaveStatusIndicator`'s, from the
        // other direction. Pinned by `SwipeRevealRowGeometryTests`.
        content()
            .background(canvasRole == .sidebar ? theme.colors.surfaceSunken : theme.colors.surfacePage)
            .overlay {
                // Present only while open or mid-swipe, so a *closed* row behaves exactly as
                // it did before this wrapper existed — which is what makes adopting it safe
                // on an untouched path.
                if isOpen || isDragging {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { close() }
                        .accessibilityHidden(true)
                }
            }
            .offset(x: offset * directionSign)
            // A background attached *after* `.offset` is laid out in the row's own
            // (unshifted) bounds and does not follow it — verified by rendering, not
            // assumed — so the strip stays pinned to the trailing edge while the content
            // slides off it. Compensating for the offset here would double the displacement.
            .background(alignment: .trailing) {
                if !stripActions.isEmpty {
                    actionStrip
                }
            }
            // **A row paints nothing outside its own bounds** — neither the strip behind it
            // nor the content sliding off it.
            //
            // Being a `background` is *not* the guarantee it looks like. A background is
            // proposed the decorated view's size, but each action button's
            // `.frame(maxHeight: .infinity)` clamps that proposal down only as far as its own
            // label's ideal height, and a 22pt glyph over a caption is ~45.7pt at the Large
            // content size. So a row at the 44pt tap-target floor — `SubpageRow`, every
            // `PagesTreeDrawer` row — had ~0.8pt of the destructive fill painted above and
            // below it: a hairline drawn between closed rows, and points of it at
            // accessibility text sizes, where the glyph grows and the row need not.
            // `DocRow` is ~58pt and swallowed the overflow, which is why the Home list
            // looked fine while the editor's Subpages list did not.
            //
            // Clipping rather than sizing the strip to a measured row height: it needs no
            // extra state, and it bounds the *sliding content* too — which otherwise draws
            // over the list's gutter, and in the drawer over the disclosure chevron beside
            // it. Pinned by `SwipeRevealRowGeometryTests`, with a negative control.
            .clipped()
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                rowWidth = $0
            }
            // A UIKit recognizer that refuses non-horizontal drags outright and declares
            // simultaneous recognition with the scroll view's own pan. A SwiftUI
            // `DragGesture` — `.simultaneousGesture` included — recognizes every drag and can
            // only discard the vertical ones after the fact, which on iOS 26 costs the
            // enclosing `ScrollView` the touch. See `SwipeRevealPanGestureRecognizer`.
            .gesture(swipeGesture)
            // A light tick each time the drag crosses the open threshold. Haptics are not motion,
            // so Reduce Motion does not gate this.
            .sensoryFeedback(.impact(weight: .light), trigger: thresholdCrossings)
            .onChange(of: isOpen) { _, open in
                guard !open, offset != 0 else { return }
                withAnimation(DocsMotion.animation(.snappy(duration: 0.25), reduceMotion: reduceMotion)) { offset = 0 }
            }
            // **Release the list-wide drag claim if this row goes away mid-swipe.**
            // `draggingRowID` is normally cleared by `onEnded`/`onCancelled`, but a row can be torn down
            // before the finger lifts — its document deleted by a background sync, a
            // co-author, or the swipe's own Delete. The per-row `@State` dies with the view;
            // the *shared* state does not, and `swipeRevealAfterScrollInteraction` early-returns
            // while anything claims to be dragging, so a stale claim would silently disable
            // close-on-scroll for the whole list until some other row completed a full drag.
            .onDisappear {
                if state.draggingRowID == id { state.draggingRowID = nil }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onActivate() }
            .accessibilityActions {
                ForEach(actions) { action in
                    Button(action.label) { action.handler() }
                }
            }
            .swipeActionsContextMenu(actions, perform: perform)
    }

    private var swipeGesture: SwipeRevealGesture {
        SwipeRevealGesture(
            onBegan: {
                guard !stripActions.isEmpty else { return }
                dragStartOffset = offset
                // A drag that starts on an already-open row begins past the threshold; starting
                // from "not past" would tick for a crossing that did not happen.
                isPastThreshold =
                    swipeRevealThresholdUpdate(
                        wasPast: false, offset: offset, stripWidth: stripWidth
                    ).isPast
                state = swipeRevealBeginningDrag(state, rowID: id)
            },
            onChanged: { translation in
                // Every callback below is gated on this row still holding the claim, so a
                // recognizer whose `onBegan` was refused (no actions) moves nothing, and a
                // stale row can never settle over whichever row is currently open.
                guard isDragging else { return }
                offset = swipeRevealOffset(
                    translation: translation * directionSign,
                    startingOffset: dragStartOffset,
                    stripWidth: stripWidth)
                let crossing = swipeRevealThresholdUpdate(
                    wasPast: isPastThreshold, offset: offset, stripWidth: stripWidth)
                isPastThreshold = crossing.isPast
                if crossing.crossed { thresholdCrossings += 1 }
            },
            onEnded: { predictedTranslation, velocity in
                guard isDragging else { return }
                isPastThreshold = false
                let predicted = swipeRevealOffset(
                    translation: predictedTranslation * directionSign,
                    startingOffset: dragStartOffset,
                    stripWidth: stripWidth)
                settle(
                    swipeRevealSettle(predictedEndOffset: predicted, stripWidth: stripWidth),
                    velocity: velocity * directionSign)
            },
            onCancelled: {
                // A cancelled drag settles from where it actually sits — the same decision a
                // release with no velocity makes. The old `DragGesture` had no cancel path at
                // all and leaned on `onDisappear` to release the claim, which left the
                // list-wide close-on-scroll rule disabled for any drag the system took away.
                guard isDragging else { return }
                isPastThreshold = false
                settle(swipeRevealSettle(predictedEndOffset: offset, stripWidth: stripWidth))
            })
    }

    private var actionStrip: some View {
        HStack(spacing: 0) {
            ForEach(stripActions) { action in
                actionButton(action)
            }
        }
        .frame(width: stripWidth)
        // Offscreen chrome, not content. Left visible to VoiceOver it puts one phantom stop
        // per action after every row — the failure that makes hand-rolled swipe rows
        // unusable with the screen reader on. The actions themselves are exposed through
        // `.accessibilityActions` above.
        .accessibilityHidden(true)
    }

    /// A swipe button or the Mac's right-click menu: the strip closes first either way.
    private func perform(_ action: SwipeRevealAction) {
        close()
        action.handler()
    }

    private func actionButton(_ action: SwipeRevealAction) -> some View {
        Button {
            perform(action)
        } label: {
            SwipeRevealActionLabel(action: action, showsCaption: swipeActionShowsCaption(dynamicTypeSize))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func close() {
        settle(.closed)
    }

    private func settle(_ outcome: SwipeRevealSettle, velocity: CGFloat = 0) {
        state = swipeRevealSettling(state, rowID: id, settle: outcome)
        let target: CGFloat = outcome == .open ? -stripWidth : 0
        let initialVelocity = DocsMotion.normalizedSpringVelocity(
            velocity: velocity, remainingDistance: target - offset)
        let spring = Animation.interpolatingSpring(.snappy(duration: 0.25), initialVelocity: initialVelocity)
        withAnimation(DocsMotion.animation(spring, reduceMotion: reduceMotion)) {
            offset = target
        }
    }
}

/// Captioned swipe actions fill their strip; icon-only actions use the shared 44pt circle.
struct SwipeRevealActionLabel: View {
    @Environment(\.docsTheme) private var theme
    let action: SwipeRevealAction
    let showsCaption: Bool

    var body: some View {
        let style = SwipeActionStyleResolver.style(role: action.role, theme: theme)
        let foreground = Color(lightHex: style.foregroundLightHex, darkHex: style.foregroundDarkHex)
        let background = Color(lightHex: style.backgroundLightHex, darkHex: style.backgroundDarkHex)
        if showsCaption {
            VStack(spacing: DocsSpacing.space3xs) {
                MaterialSymbol(action.icon, size: 22)
                Text(action.label)
                    .font(DocsFont.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(background)
            .contentShape(Rectangle())
        } else {
            MaterialSymbol(action.icon, size: 22, scales: false)
                .foregroundStyle(foreground)
                .frame(width: DocsSpacing.rowMinHeight, height: DocsSpacing.rowMinHeight)
                .background(background, in: Circle())
                .contentShape(Circle())
        }
    }
}

// MARK: - Preview

private struct SwipeRevealRowPreview: View {
    @Environment(\.docsTheme) private var theme
    @State private var state = SwipeRevealState<String>()

    private let rows = ["Q3 Planning", "Roadmap", "Meeting notes"]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows, id: \.self) { title in
                SwipeRevealRow(
                    id: title,
                    state: $state,
                    actions: [
                        SwipeRevealAction(id: "pin", icon: .push_pin, label: "Pin", role: .brand) {},
                        SwipeRevealAction(id: "delete", icon: .delete, label: "Delete", role: .destructive) {},
                    ],
                    accessibilityLabel: title,
                    onActivate: {}
                ) {
                    DocRow(title: title, date: "3 days ago")
                }
            }
        }
    }
}

#Preview("Swipe Reveal Row — light") {
    SwipeRevealRowPreview()
        .environment(LocalizationStore())
        .preferredColorScheme(.light)
}

#Preview("Swipe Reveal Row — dark") {
    SwipeRevealRowPreview()
        .environment(LocalizationStore())
        .preferredColorScheme(.dark)
}

#Preview("Swipe Reveal Row — one action, accessibility size") {
    SwipeRevealRowPreview()
        .environment(LocalizationStore())
        .environment(\.dynamicTypeSize, .accessibility3)
}

extension View {
    /// A row's actions as a menu: right-click on the Mac, long-press on iPhone and iPad — the
    /// same menu a pinned card offers, so the rows below the shelf are not the only place an
    /// action is hard to reach. Always attached, so a row whose actions come and go keeps its
    /// identity; an empty menu shows nothing.
    ///
    /// Each row shows its icon at the size the editor's menus use: a menu is a `UIMenu` on the
    /// Mac and draws images, so the glyph has to be a template image, not `Text`.
    @ViewBuilder func swipeActionsContextMenu(
        _ actions: [SwipeRevealAction], perform: @escaping (SwipeRevealAction) -> Void
    ) -> some View {
        contextMenu {
            ForEach(actions) { action in
                Button(role: action.role == .destructive ? .destructive : nil) {
                    perform(action)
                } label: {
                    Label {
                        Text(action.label)
                    } icon: {
                        action.icon.templateImage(pointSize: 22)
                    }
                }
            }
        }
    }
}
