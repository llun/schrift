import Observation
import SwiftUI
import UIKit

/// The native surface's real, accessible block controls: a checkbox button per
/// visible checklist item, a language menu per visible code block and a
/// disclosure button per visible toggle, placed over their fragments, plus the
/// VoiceOver Headings rotor. Each checkbox or language action is one durable
/// prop command through the input coordinator; without one (the read-only
/// reader) those controls show their state but are disabled. Folding is view
/// state, so the disclosure button works in the reader too.
///
/// Also the TextKit 2 layout delegate, so every fragment is a
/// `NativeBlockFragment` that reads its theme and labels here, and the content
/// storage delegate that leaves a folded toggle's children out of layout.
@MainActor
final class NativeBlockControls: NSObject, @preconcurrency NSTextLayoutManagerDelegate,
    @preconcurrency NSTextContentStorageDelegate, UIGestureRecognizerDelegate
{
    private weak var textView: NativeTextView?
    /// The surface whose fold state decides which paragraphs are laid out.
    weak var surface: NativeTextSurface? {
        didSet {
            guard surface !== oldValue else { return }
            connectAspectRatios()
            connectDocumentTitle()
        }
    }
    private(set) var checkboxes: [String: UIButton] = [:]
    private(set) var languageButtons: [String: UIButton] = [:]
    private(set) var toggleButtons: [String: UIButton] = [:]
    /// The Options button on each visible media card while editing (its inspector).
    private(set) var mediaOptionButtons: [String: UIButton] = [:]
    @ObservationIgnored var onToggleCheckbox: ((String) -> Void)?

    var orderedControlViews: [UIView] {
        Array(checkboxes.values) + Array(languageButtons.values) + Array(toggleButtons.values)
            + Array(mediaOptionButtons.values)
    }

    func controlViews(for blockID: String) -> [UIView] {
        var views: [UIView] = []
        if let checkbox = checkboxes[blockID] { views.append(checkbox) }
        if let toggle = toggleButtons[blockID] { views.append(toggle) }
        if let language = languageButtons[blockID] { views.append(language) }
        if let options = mediaOptionButtons[blockID] { views.append(options) }
        return views
    }

    /// The display theme (a personal preference, never document data). A
    /// change only redraws.
    var theme: AppTheme = .white {
        didSet { if theme != oldValue { invalidateChrome() } }
    }
    var labels = NativeEditorLabels() {
        didSet { if labels != oldValue { invalidateChrome() } }
    }
    /// A source surface (`mathBlock`, `diagram`, inline `math`) has no code
    /// language of its own, so it shows no language control.
    var showsCodeLanguage = true
    var traits: UITraitCollection { textView?.traitCollection ?? .current }

    // MARK: Attachment previews (PR06e)

    /// The app's image loader (`ImageLoader`), owner of requests, consent and
    /// the offline cache. Nil issues no request: image previews stay
    /// placeholders.
    var images: ImageLoader? {
        didSet {
            if images !== oldValue {
                clearApprovedExternalMedia()
                connectAspectRatios()
            }
        }
    }

    var posters: VideoPosterLoader? {
        didSet {
            if posters !== oldValue {
                clearApprovedExternalMedia()
                connectAspectRatios()
            }
        }
    }

    /// The document's server origin (`siteOrigin(for: serverURL)`). Images
    /// load only through a loader whose session is this server's, as
    /// `MarkdownImageView.matchesSession` requires.
    var serverOrigin = "" {
        didSet {
            if serverOrigin != oldValue {
                clearApprovedExternalMedia()
                connectAspectRatios()
            }
        }
    }

    /// `images`, only while its session belongs to this document's server.
    var sessionImages: ImageLoader? {
        guard let images, images.scope?.serverOrigin == serverOrigin else { return nil }
        return images
    }

    /// `posters`, only while its session belongs to this document's server.
    var sessionPosters: VideoPosterLoader? {
        guard let posters, posters.scope?.serverOrigin == serverOrigin else { return nil }
        return posters
    }

    /// External media URLs consented by the user during this view session,
    /// retained across attachment restyles and `NSCache` evictions until the
    /// session, loader, or server origin changes.
    private var approvedExternalURLs: Set<String> = []
    private var approvedExternalScope: ImageCacheScope?
    private var pendingAspectRatioRefresh = false
    private var aspectRatioRefreshTask: Task<Void, Never>?

    private func clearApprovedExternalMedia() {
        approvedExternalURLs.removeAll()
        approvedExternalScope = nil
    }

    private func syncApprovedExternalScope() {
        let scope = sessionImages?.scope ?? sessionPosters?.scope
        if approvedExternalScope != scope {
            approvedExternalURLs.removeAll()
            approvedExternalScope = scope
        }
    }

    func isExternalMediaApproved(_ key: String) -> Bool {
        syncApprovedExternalScope()
        return approvedExternalURLs.contains(key)
    }

    func approveExternalMedia(_ key: String) {
        syncApprovedExternalScope()
        approvedExternalURLs.insert(key)
    }

    private func connectAspectRatios() {
        guard images != nil || posters != nil else {
            surface?.aspectRatio = nil
            return
        }
        surface?.aspectRatio = { [weak self] key in
            if let videoURL = VideoPosterLoader.posterURL(fromKey: key) {
                return self?.sessionPosters?.posterAspectRatio(for: videoURL)
            }
            guard let loader = self?.sessionImages else { return nil }
            return URL(string: key).flatMap { loader.aspectRatio(for: $0) }
        }
        surface?.refreshAttachmentGeometry()
    }

    struct AspectRatioScrollAnchor {
        let location: Int
        let minY: CGFloat
        let offsetBefore: CGFloat
    }

    /// Coalesces decoded image aspect-ratio updates onto a single main-actor
    /// pass, compensating scroll offset for any off-screen cards strictly above
    /// the visible viewport once relayout settles.
    func noteMediaAspectRatioLoaded(for key: String) {
        guard surface != nil else { return }
        pendingAspectRatioRefresh = true
        textView?.setNeedsLayout()
        guard aspectRatioRefreshTask == nil else { return }
        aspectRatioRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.aspectRatioRefreshTask = nil
            self.flushPendingAspectRatioRefresh(requestLayout: true)
        }
    }

    func flushPendingAspectRatioRefresh(requestLayout: Bool = true) {
        guard pendingAspectRatioRefresh else { return }
        if requestLayout, let textView, textView.window != nil {
            textView.setNeedsLayout()
            textView.layoutIfNeeded()
            return
        }
        let anchor = prepareAspectRatioRefresh()
        completeAspectRatioRefresh(anchor)
        if requestLayout {
            textView?.setNeedsLayout()
        }
    }

    private func fragmentLocation(
        _ fragment: NSTextLayoutFragment,
        surface: NativeTextSurface,
        content: NSTextContentManager
    ) -> Int? {
        if let id = (fragment as? NativeBlockFragment)?.blockID,
            let entry = surface.rangeIndex.entry(for: id)
        {
            return entry.range.location
        }
        let offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        return offset == NSNotFound ? nil : offset
    }

    private func captureViewportAnchor(
        in textView: NativeTextView,
        surface: NativeTextSurface,
        offsetBefore: CGFloat
    ) -> AspectRatioScrollAnchor? {
        guard let layout = textView.textLayoutManager,
            let content = layout.textContentManager
        else { return nil }
        layout.textViewportLayoutController.layoutViewport()
        guard let viewport = layout.textViewportLayoutController.viewportRange else { return nil }
        // The document header scrolls with the text inside `contentInset.top`; only the safe area covers the text.
        let visibleMinY = textView.bounds.minY + textView.adjustedContentInset.top - textView.contentInset.top
        var anchor: AspectRatioScrollAnchor?
        layout.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else {
                return false
            }
            let frame = fragment.layoutFragmentFrame
            guard fragment.state == .layoutAvailable,
                frame.height > 0,
                frame.maxY + textView.textContainerInset.top > visibleMinY
            else { return true }
            guard let location = self.fragmentLocation(fragment, surface: surface, content: content),
                location < surface.storage.length
            else { return true }
            anchor = AspectRatioScrollAnchor(
                location: location,
                minY: frame.minY,
                offsetBefore: offsetBefore)
            return false
        }
        return anchor
    }

    /// Snapshots the first visible block from TextKit 2's viewport in O(1)
    /// before attachment geometry refreshes, applies the pending attachment
    /// update, and returns the anchor whenever a block strictly above it was
    /// restyled so `completeAspectRatioRefresh` can keep the viewport still
    /// after `super.layoutSubviews()` settles.
    func prepareAspectRatioRefresh() -> AspectRatioScrollAnchor? {
        guard pendingAspectRatioRefresh else { return nil }
        pendingAspectRatioRefresh = false
        aspectRatioRefreshTask?.cancel()
        aspectRatioRefreshTask = nil
        guard let surface, let textView else { return nil }

        let minOffsetY = -textView.adjustedContentInset.top
        let offsetBefore = textView.contentOffset.y
        var anchorCandidate: AspectRatioScrollAnchor?
        if textView.panGestureRecognizer.isEnabled,
            textView.isScrollEnabled,
            offsetBefore > minOffsetY
        {
            anchorCandidate = captureViewportAnchor(
                in: textView, surface: surface, offsetBefore: offsetBefore)
        }

        let refresh = surface.refreshAttachmentGeometry()
        guard let anchorCandidate, refresh.hasEdits(before: anchorCandidate.location) else {
            return nil
        }
        return anchorCandidate
    }

    /// Ensures `anchor`'s fragment is laid out after `super.layoutSubviews()`
    /// (relocating TextKit 2's viewport to `anchor` whenever the post-edit
    /// viewport missed it), measures its actual movement, and compensates
    /// `contentOffset.y` to keep the anchor stationary on screen.
    func completeAspectRatioRefresh(_ anchor: AspectRatioScrollAnchor?) {
        guard let anchor,
            let surface,
            let textView,
            let layout = textView.textLayoutManager,
            let content = layout.textContentManager,
            anchor.location < surface.storage.length,
            let location = content.location(content.documentRange.location, offsetBy: anchor.location)
        else { return }

        let minOffsetY = -textView.adjustedContentInset.top
        var measuredOffset = anchor.offsetBefore
        for _ in 0..<4 {
            layout.textViewportLayoutController.layoutViewport()
            var fragment = layout.textLayoutFragment(for: location)
            let isLaidOut =
                if let fragment, fragment.state == .layoutAvailable, fragment.layoutFragmentFrame.height > 0 {
                    true
                } else {
                    false
                }
            if !isLaidOut {
                let relocatedMinY = layout.textViewportLayoutController.relocateViewport(to: location)
                textView.contentOffset.y = max(minOffsetY, anchor.offsetBefore + (relocatedMinY - anchor.minY))
                layout.textViewportLayoutController.layoutViewport()
                fragment = layout.textLayoutFragment(for: location)
            }
            guard let fragment,
                fragment.state != .none,
                fragment.layoutFragmentFrame.height > 0
            else {
                // The anchor is not laid out: keep the last measured offset (or the user's), not the relocation's guess.
                textView.contentOffset.y = measuredOffset
                layout.textViewportLayoutController.layoutViewport()
                return
            }
            let measuredDelta = fragment.layoutFragmentFrame.minY - anchor.minY
            let targetOffset = max(minOffsetY, anchor.offsetBefore + measuredDelta)
            measuredOffset = targetOffset
            if fragment.state == .layoutAvailable, abs(textView.contentOffset.y - targetOffset) < 0.25 {
                if textView.contentOffset.y != targetOffset {
                    textView.contentOffset.y = targetOffset
                }
                break
            }
            textView.contentOffset.y = targetOffset
        }
        layout.textViewportLayoutController.layoutViewport()
    }

    private var documentTitleStorage: (@MainActor (UUID) -> String?)?

    /// Cached title resolver for linked document chips, wired from the editor view model.
    var documentTitle: (@MainActor (UUID) -> String?)? {
        get { documentTitleStorage }
        set { setDocumentTitle(newValue, refresh: true) }
    }

    /// Installs `provider` on the controls and surface, refreshing attachment geometry only when
    /// `refresh` is true so keystroke-driven SwiftUI updates do not re-walk storage.
    func setDocumentTitle(_ provider: (@MainActor (UUID) -> String?)?, refresh: Bool) {
        documentTitleStorage = provider
        surface?.documentTitle = provider
        if refresh, provider != nil {
            surface?.refreshAttachmentGeometry()
        }
    }

    private func connectDocumentTitle() {
        surface?.documentTitle = documentTitleStorage
        if documentTitleStorage != nil {
            surface?.refreshAttachmentGeometry()
        }
    }
    /// Offline, the loader shows cached bytes and issues no request.
    var isOffline = false
    /// A tap (or VoiceOver activation) on a table's card opens the table
    /// editor (PR11a), with the block id.
    var onOpenTable: ((String) -> Void)?
    /// A tap (or VoiceOver activation) on a column group's card opens the
    /// column editor (PR12a), with the group's block id.
    var onOpenColumns: ((String) -> Void)?
    /// A media block's inspector, with the block id: its card's Options
    /// button, or a tap on a card with nothing to play or preview yet.
    var onOpenMedia: ((String) -> Void)?
    /// A tap on a media card that plays or previews its file
    /// (`NativeMediaPresenter`); a test records the request instead.
    lazy var onShowMedia: (NativeMediaTap, UIView) -> Void = { [weak self] tap, view in
        guard let self else { return }
        NativeMediaPresenter.show(tap, from: view, controls: self)
    }
    /// The app's attachment loader: an upload on this server plays or
    /// previews from the file it downloads and caches. Nil shows nothing.
    var attachments: AttachmentLoader?
    /// Another site's video or audio (or this server's, off the attachment shape) downloads
    /// through this cookie-free client before it plays.
    var remoteMedia = RemoteMediaClient.shared
    /// The editor's uploads: a queued upload's card plays its local bytes, and active uploads
    /// mirror determinate progress here without re-rendering SwiftUI's text canvas.
    weak var observedUploads: NativeMediaUploads? {
        didSet {
            guard observedUploads !== oldValue else { return }
            syncUploadProgressObservation()
        }
    }
    var mediaUploads: NativeMediaUploads? { observedUploads ?? textView?.inputCoordinator?.mediaUploads }
    /// A tap (or VoiceOver action) on an enabled inline page link chip opens
    /// that document (PR13c1), with the target UUID and optional `blockId`.
    var onOpenDocument: ((UUID, String) -> Void)?
    /// A tap (or VoiceOver activation/action) on a `.source` preview card or an
    /// inline `.math` chip opens the focused source editor (PR14).
    var onOpenSource: ((NativeSourceRequest) -> Void)?
    /// The media blocks whose upload is queued or runs (PR13a, PR13b), and
    /// those whose upload failed: their realised cards say so.
    var uploadingBlocks: Set<String> = [] {
        didSet {
            guard uploadingBlocks != oldValue else { return }
            for view in attachmentViews.allObjects { view.applyUploadState() }
            syncUploadProgressObservation()
        }
    }
    var waitingUploads: Set<String> = [] {
        didSet {
            guard waitingUploads != oldValue else { return }
            for view in attachmentViews.allObjects { view.applyUploadState() }
        }
    }
    var failedUploads: Set<String> = [] {
        didSet {
            guard failedUploads != oldValue else { return }
            for view in attachmentViews.allObjects { view.applyUploadState() }
        }
    }
    /// Determinate upload progress (0...1) per block id; updates only the realised card for each
    /// changed block without touching `NSTextStorage` or SwiftUI.
    var uploadProgress: [String: Double] = [:] {
        didSet {
            guard uploadProgress != oldValue else { return }
            for view in attachmentViews.allObjects {
                let id = view.content.blockID
                if uploadProgress[id] != oldValue[id] {
                    view.applyUploadState()
                }
            }
        }
    }
    private var uploadProgressObservationID = 0

    private func syncUploadProgressObservation() {
        uploadProgressObservationID &+= 1
        guard !uploadingBlocks.isEmpty, let uploads = observedUploads else {
            if !uploadProgress.isEmpty { uploadProgress = [:] }
            return
        }
        observeUploadProgress(uploads, generation: uploadProgressObservationID)
    }

    private func observeUploadProgress(_ uploads: NativeMediaUploads, generation: Int) {
        guard generation == uploadProgressObservationID, !uploadingBlocks.isEmpty, observedUploads === uploads else {
            return
        }
        let next = withObservationTracking {
            uploads.uploadProgress
        } onChange: { [weak self, weak uploads] in
            Task { @MainActor [weak self, weak uploads] in
                guard let self, let uploads else { return }
                self.observeUploadProgress(uploads, generation: generation)
            }
        }
        if uploadProgress != next {
            uploadProgress = next
        }
    }
    /// Every preview view TextKit realised: the bounded-realisation seam.
    private(set) var attachmentViewLoads = 0
    let attachmentViews = NSHashTable<NativeAttachmentView>.weakObjects()

    func attachmentViewDidLoad(_ view: NativeAttachmentView) {
        attachmentViewLoads += 1
        attachmentViews.add(view)
    }

    /// The realised previews currently in the view hierarchy.
    var visibleAttachmentViews: [NativeAttachmentView] {
        attachmentViews.allObjects.filter { $0.window != nil && $0.superview != nil }
    }

    /// Tells the surface the usable width, before UIKit lays out text, so
    /// attachment paragraphs are sized for this width. A storage edit only
    /// when the width (or a known image ratio) changed.
    func updateAttachmentWidth() {
        guard let textView, let surface else { return }
        let width =
            textView.bounds.width - textView.textContainerInset.left - textView.textContainerInset.right - 2
            * textView.textContainer.lineFragmentPadding
        guard width > 0, width.rounded(.down) != surface.attachmentGeometry.width else { return }
        surface.updateAttachmentWidth(width)
    }

    /// Offered in the code block's menu; a block's own language is always
    /// listed too, so no stored value is hidden or rewritten.
    static let codeLanguages = [
        "text", "bash", "c", "cpp", "csharp", "css", "go", "html", "java", "javascript", "json", "kotlin",
        "markdown", "php", "python", "ruby", "rust", "sql", "swift", "typescript", "xml", "yaml",
    ]

    init(textView: NativeTextView) {
        self.textView = textView
        super.init()
        // A patch (a tick, a language, a peer's edit) changes the attributes the
        // controls show; re-place them on the next layout pass.
        NotificationCenter.default.addObserver(
            self, selector: #selector(storageDidEdit), name: NSTextStorage.didProcessEditingNotification,
            object: textView.textStorage)
    }

    @objc private func storageDidEdit() {
        textView?.setNeedsLayout()
    }

    /// A bundled Material glyph as a template image, at a point size that follows the editor's
    /// text size. A Material glyph fills about three quarters of its point size, so `size` is
    /// larger than the text it sits beside.
    private func glyph(
        _ icon: MaterialIcon, size: CGFloat, fill: Bool = false, relativeTo style: UIFont.TextStyle
    ) -> UIImage? {
        icon.uiImage(
            pointSize: UIFontMetrics(forTextStyle: style).scaledValue(for: size, compatibleWith: traits), fill: fill)
    }

    func color(_ role: KeyPath<DocsColors, Color>) -> UIColor {
        UIColor(theme.colors[keyPath: role]).resolvedColor(with: traits)
    }

    // MARK: - NSTextLayoutManagerDelegate

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        let fragment = NativeBlockFragment(textElement: textElement, range: textElement.elementRange)
        fragment.controls = self
        return fragment
    }

    // MARK: - NSTextContentStorageDelegate (folding)

    /// A folded toggle's children are not enumerated, so TextKit 2 neither
    /// lays them out nor draws them, and the viewport, caret navigation and
    /// controls skip them. Storage still holds them: the surface equals the
    /// projection while they are hidden.
    func textContentManager(
        _ textContentManager: NSTextContentManager, shouldEnumerate textElement: NSTextElement,
        options: NSTextContentManager.EnumerationOptions = []
    ) -> Bool {
        guard let surface, let location = textElement.elementRange?.location else { return true }
        let offset = textContentManager.offset(from: textContentManager.documentRange.location, to: location)
        return !surface.isHidden(atUTF16: offset)
    }

    /// Strips attachment line-height bounds from a document-ending placeholder
    /// separator newline so TextKit 2's trailing extra empty line does not
    /// inherit the attachment's `lineHeight` and double its height (at either
    /// the document root or inside a column).
    func textContentStorage(
        _ textContentStorage: NSTextContentStorage, textParagraphWith range: NSRange
    ) -> NSTextParagraph? {
        guard let attributed = textContentStorage.attributedString,
            range.length >= 2,
            NSMaxRange(range) == attributed.length,
            attributed.attribute(.nativePlaceholder, at: range.location, effectiveRange: nil) as? Bool == true
        else { return nil }
        let lastOffset = NSMaxRange(range) - 1
        guard (attributed.string as NSString).character(at: lastOffset) == 0x0A,
            attributed.attribute(.nativeSeparator, at: lastOffset, effectiveRange: nil) as? Bool == true,
            let style = attributed.attribute(.paragraphStyle, at: lastOffset, effectiveRange: nil) as? NSParagraphStyle,
            style.minimumLineHeight > 0 || style.maximumLineHeight > 0,
            let separator = style.mutableCopy() as? NSMutableParagraphStyle
        else { return nil }
        let slice = NSMutableAttributedString(attributedString: attributed.attributedSubstring(from: range))
        separator.minimumLineHeight = 0
        separator.maximumLineHeight = 0
        slice.addAttribute(.paragraphStyle, value: separator, range: NSRange(location: slice.length - 1, length: 1))
        return NSTextParagraph(attributedString: slice)
    }

    /// Re-lays out after a fold change. Storage and the replica are untouched.
    func foldDidChange() {
        invalidateChrome()
    }

    /// Redraws the laid-out fragments (theme, labels, light/dark). Storage and
    /// the replica are untouched; TextKit re-lays out only the viewport.
    func invalidateChrome() {
        for view in attachmentViews.allObjects { view.applyTheme() }
        textView?.blockDragController?.applyTheme()
        guard let textView, let layout = textView.textLayoutManager else { return }
        layout.invalidateLayout(for: layout.documentRange)
        textView.setNeedsLayout()
    }

    // MARK: - Controls over the viewport

    /// Places a control over each visible checklist item and code block and
    /// drops the rest: work is bounded by the viewport, never the document.
    func layoutControls() {
        guard let textView, let layout = textView.textLayoutManager else { return }
        // UIKit lays out the viewport after this view's own layout pass; settle
        // it first so the controls match what is on screen now.
        layout.textViewportLayoutController.layoutViewport()
        guard let viewport = layout.textViewportLayoutController.viewportRange else { return }
        let enabled = textView.isEditable && textView.inputCoordinator != nil
        let checkboxEnabled = textView.inputCoordinator?.canToggleCheckbox == true
        var visibleChecks = Set<String>()
        var visibleCode = Set<String>()
        var visibleToggles = Set<String>()
        var visibleMedia = Set<String>()
        layout.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else {
                return false
            }
            guard let fragment = fragment as? NativeBlockFragment, let id = fragment.blockID,
                let paragraph = fragment.textElement as? NSTextParagraph, paragraph.attributedString.length > 0
            else { return true }
            let attributes = paragraph.attributedString.attributes(at: 0, effectiveRange: nil)
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: textView.textContainerInset.top)
            // Where this block's text starts, from the view's leading edge.
            let indent = (attributes[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0
            let lead = textView.textContainerInset.left + textView.textContainer.lineFragmentPadding
            if attributes[.nativeToggle] as? Bool == true {
                visibleToggles.insert(id)
                let midY = fragment.firstLineMetrics?.midY ?? frame.height / 2
                let size = Self.toggleButtonSize(traits: traits)
                let button = toggleButtons[id] ?? makeToggle(id)
                configure(
                    toggle: button, expanded: surface?.isExpanded(id) == true, summary: blockTextSummary(for: id))
                let inset = CGFloat(attributes[.nativeDepth] as? Int ?? 0) * gutter(textView)
                button.frame = CGRect(
                    x: lead + inset + (indent - inset) / 2 - size / 2, y: frame.minY + midY - size / 2, width: size,
                    height: size)
            }
            if enabled, let type = fragment.blockType, MediaBlock.isMediaLike(type), let card = attachmentView(id) {
                visibleMedia.insert(id)
                let button = mediaOptionButtons[id] ?? makeMediaOptions(id)
                configure(mediaOptions: button, summary: card.content.label)
                // The card's top trailing corner, over the card.
                let cardFrame = card.convert(card.bounds, to: textView)
                let size = Self.mediaOptionsButtonSize(traits: traits)
                button.frame = CGRect(x: cardFrame.maxX - size, y: cardFrame.minY, width: size, height: size)
                textView.bringSubviewToFront(button)
            }
            switch fragment.blockType {
            case "checkListItem":
                visibleChecks.insert(id)
                let midY = fragment.firstLineMetrics?.midY ?? frame.height / 2
                let size = Self.checkboxButtonSize(traits: traits)
                let button = checkboxes[id] ?? makeCheckbox(id)
                configure(
                    checkbox: button, checked: attributes[.nativeChecked] as? Bool == true, enabled: checkboxEnabled,
                    summary: blockTextSummary(for: id))
                // The gutter after the depth's indent (PR06a).
                let inset = CGFloat(attributes[.nativeDepth] as? Int ?? 0) * gutter(textView)
                button.frame = CGRect(
                    x: lead + inset + (indent - inset) / 2 - size / 2, y: frame.minY + midY - size / 2, width: size,
                    height: size)
            case "codeBlock" where showsCodeLanguage:
                visibleCode.insert(id)
                let language = attributes[.nativeCodeLanguage] as? String ?? "text"
                let button = languageButtons[id] ?? makeLanguageButton(id)
                configure(
                    language: button, blockID: id, language: language, enabled: enabled,
                    summary: blockTextSummary(for: id))
                let header = (attributes[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacingBefore ?? 0
                let top = frame.minY + (fragment.firstLineMetrics?.minY ?? header) - header
                let width = (layout.textContainer?.size.width ?? frame.width) - indent
                let fitted = button.sizeThatFits(CGSize(width: width, height: header))
                button.frame = CGRect(
                    x: lead + indent, y: top, width: min(fitted.width, width), height: max(header, DocsSpacing.spaceLG))
            default:
                break
            }
            return true
        }
        // Dense list rows sit closer than a 44 pt target, so neighbouring checkboxes and toggles
        // overlap. Each shrinks to the half-gap toward its nearest overlapping neighbour on
        // both sides, so the target never crosses the midpoint and the box stays on its row.
        let placed = (visibleChecks.compactMap { checkboxes[$0] } + visibleToggles.compactMap { toggleButtons[$0] })
            .sorted { $0.frame.midY < $1.frame.midY }
        let frames = placed.map(\.frame)
        for (index, button) in placed.enumerated() {
            var half = frames[index].height / 2
            if index > 0, frames[index - 1].intersects(frames[index]) {
                half = min(half, (frames[index].midY - frames[index - 1].midY) / 2)
            }
            if index + 1 < frames.count, frames[index + 1].intersects(frames[index]) {
                half = min(half, (frames[index + 1].midY - frames[index].midY) / 2)
            }
            button.frame = frames[index].insetBy(dx: 0, dy: frames[index].height / 2 - half)
        }
        for (id, button) in checkboxes where !visibleChecks.contains(id) {
            button.removeFromSuperview()
            checkboxes[id] = nil
        }
        for (id, button) in languageButtons where !visibleCode.contains(id) {
            button.removeFromSuperview()
            languageButtons[id] = nil
        }
        for (id, button) in toggleButtons where !visibleToggles.contains(id) {
            button.removeFromSuperview()
            toggleButtons[id] = nil
        }
        for (id, button) in mediaOptionButtons where !visibleMedia.contains(id) {
            button.removeFromSuperview()
            mediaOptionButtons[id] = nil
        }
    }

    /// Combines a control's plain action name with a short summary of its block
    /// so VoiceOver can distinguish repeated buttons across a list.
    static func controlAccessibilityLabel(action: String, summary: String?) -> String {
        guard let summary, !summary.isEmpty, summary != action else { return action }
        return "\(action), \(summary)"
    }

    /// Checkbox button size: grows with the Dynamic Type checkbox glyph, never under 44 pt.
    static func checkboxButtonSize(traits: UITraitCollection) -> CGFloat {
        let glyphSize = UIFontMetrics(forTextStyle: .body).scaledValue(
            for: EditorBlockMetrics.checkboxSize, compatibleWith: traits)
        return max(DocsSpacing.rowMinHeight, ceil(glyphSize))
    }

    /// Toggle button size: grows with the Dynamic Type disclosure glyph, never under 44 pt.
    static func toggleButtonSize(traits: UITraitCollection) -> CGFloat {
        let glyphSize = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 24, compatibleWith: traits)
        return max(DocsSpacing.rowMinHeight, ceil(glyphSize))
    }

    /// Media-options button size: grows with the glyph so both the button and its dark
    /// capsule disc (inset by `space2xs`) stay wider than the glyph, never under 44 pt.
    static func mediaOptionsButtonSize(traits: UITraitCollection) -> CGFloat {
        let glyphSize = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 20, compatibleWith: traits)
        let discSize = ceil(glyphSize) + 2 * DocsSpacing.space2xs
        return max(DocsSpacing.rowMinHeight, discSize + 2 * DocsSpacing.space2xs)
    }

    private func blockTextSummary(for blockID: String) -> String? {
        guard let surface, let position = surface.rangeIndex.position(for: blockID),
            surface.blocks.indices.contains(position)
        else { return nil }
        return NativeBlockDragAnnouncement.textSummary(of: surface.blocks[position], labels: labels)
    }

    private func attachmentView(_ blockID: String) -> NativeAttachmentView? {
        attachmentViews.allObjects.first { $0.content.blockID == blockID && $0.window != nil && $0.superview != nil }
    }

    /// A media card's Options button: "⋯" on a dark disc, legible over a photo,
    /// at least a 44 pt target. A tap opens the block's inspector.
    private func makeMediaOptions(_ blockID: String) -> UIButton {
        let button = UIButton(configuration: .plain())
        button.isAccessibilityElement = true
        button.accessibilityTraits = .button
        button.accessibilityIdentifier = "nativeEditor.mediaOptions.\(blockID)"
        button.addAction(
            UIAction { [weak self] _ in self?.onOpenMedia?(blockID) }, for: .primaryActionTriggered)
        textView?.addSubview(button)
        mediaOptionButtons[blockID] = button
        return button
    }

    private func configure(mediaOptions button: UIButton, summary: String?) {
        let action = labels.mediaOptions
        button.accessibilityLabel = Self.controlAccessibilityLabel(action: action, summary: summary)
        button.accessibilityUserInputLabels = [action]
        let glyphSize = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 20, compatibleWith: traits)
        if let existing = button.configuration?.image?.size.width, abs(existing - glyphSize) < 0.5 {
            return
        }
        var configuration = UIButton.Configuration.plain()
        configuration.image = glyph(.more_horiz, size: 20, relativeTo: .footnote)
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .white
        configuration.background.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        configuration.background.backgroundInsets = NSDirectionalEdgeInsets(
            top: DocsSpacing.space2xs, leading: DocsSpacing.space2xs, bottom: DocsSpacing.space2xs,
            trailing: DocsSpacing.space2xs)
        configuration.cornerStyle = .capsule
        button.configuration = configuration
    }

    private func gutter(_ textView: UITextView) -> CGFloat {
        UIFontMetrics(forTextStyle: .body).scaledValue(
            for: NativeBlockMetrics.listGutter, compatibleWith: textView.traitCollection)
    }

    /// The disclosure triangle: a real button whose value says whether the
    /// toggle is expanded. A tap folds or unfolds it (view state only).
    private func makeToggle(_ blockID: String) -> UIButton {
        let button = UIButton(configuration: .plain())
        button.isAccessibilityElement = true
        button.accessibilityIdentifier = "nativeEditor.toggle.\(blockID)"
        button.addAction(
            UIAction { [weak self] _ in
                guard let surface = self?.surface else { return }
                surface.setExpanded(blockID, !surface.isExpanded(blockID))
            }, for: .primaryActionTriggered)
        textView?.addSubview(button)
        toggleButtons[blockID] = button
        return button
    }

    private func configure(toggle button: UIButton, expanded: Bool, summary: String?) {
        var configuration = UIButton.Configuration.plain()
        configuration.image = glyph(expanded ? .expand_more : .chevron_right, size: 24, relativeTo: .footnote)
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = color(\.textSecondary)
        if button.configuration != configuration { button.configuration = configuration }
        // BlockNote's fixed name + block summary for VoiceOver, plain action name for Voice Control.
        button.accessibilityLabel = Self.controlAccessibilityLabel(action: labels.toggle, summary: summary)
        button.accessibilityUserInputLabels = [labels.toggle]
        button.accessibilityValue = expanded ? labels.expanded : labels.collapsed
        button.accessibilityExpandedStatus = expanded ? .expanded : .collapsed
        button.accessibilityTraits = .button
    }

    private func makeCheckbox(_ blockID: String) -> UIButton {
        let button = UIButton(configuration: .plain())
        button.isAccessibilityElement = true
        button.accessibilityIdentifier = "nativeEditor.checkbox.\(blockID)"
        button.addAction(
            UIAction { [weak self, weak button] _ in
                // The person's own tap only: a peer's tick never reaches this action.
                UISelectionFeedbackGenerator().selectionChanged()
                if DocsMotion.checklistPulses(reduceMotion: UIAccessibility.isReduceMotionEnabled) {
                    button?.layer.add(DocsMotion.checklistPulseLayerAnimation(), forKey: "checklistPulse")
                }
                if let onToggleCheckbox = self?.onToggleCheckbox {
                    onToggleCheckbox(blockID)
                } else {
                    _ = self?.textView?.inputCoordinator?.toggleCheckbox(blockID: blockID)
                }
            },
            for: .primaryActionTriggered)
        textView?.addSubview(button)
        checkboxes[blockID] = button
        return button
    }

    private func configure(checkbox button: UIButton, checked: Bool, enabled: Bool, summary: String?) {
        var configuration = UIButton.Configuration.plain()
        configuration.image = glyph(
            checked ? .check_box : .check_box_outline_blank, size: EditorBlockMetrics.checkboxSize, fill: checked,
            relativeTo: .body)
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = checked ? color(\.brandFill) : color(\.textTertiary)
        if button.configuration != configuration { button.configuration = configuration }
        button.isEnabled = enabled
        // The checkbox's words: action + block summary for VoiceOver, plain action for Voice Control.
        let action = checked ? labels.markNotDone : labels.markDone
        button.accessibilityLabel = Self.controlAccessibilityLabel(action: action, summary: summary)
        button.accessibilityUserInputLabels = [action]
        button.accessibilityValue = checked ? labels.done : labels.notDone
        button.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
    }

    private func makeLanguageButton(_ blockID: String) -> UIButton {
        let button = CodeLanguageButton(configuration: .plain())
        button.isAccessibilityElement = true
        button.accessibilityIdentifier = "nativeEditor.codeLanguage.\(blockID)"
        button.showsMenuAsPrimaryAction = true
        textView?.addSubview(button)
        languageButtons[blockID] = button
        return button
    }

    private func configure(
        language button: UIButton, blockID: String, language: String, enabled: Bool, summary: String?
    ) {
        button.isEnabled = enabled
        button.accessibilityLabel = Self.controlAccessibilityLabel(action: labels.codeLanguage, summary: summary)
        button.accessibilityValue = language
        button.accessibilityUserInputLabels =
            language.isEmpty || language == labels.codeLanguage
            ? [labels.codeLanguage]
            : [labels.codeLanguage, language]
        // Rebuilt only when the language changes, not on every scroll.
        guard button.configuration?.title != language || button.menu == nil else { return }
        var configuration = UIButton.Configuration.plain()
        configuration.title = language
        configuration.image = glyph(.unfold_more, size: 16, relativeTo: .caption2)
        configuration.imagePlacement = .trailing
        configuration.imagePadding = DocsSpacing.space3xs
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = color(\.textSecondary)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .footnote)
            return attributes
        }
        button.configuration = configuration
        let options = Self.codeLanguages.contains(language) ? Self.codeLanguages : [language] + Self.codeLanguages
        button.menu = UIMenu(
            title: labels.codeLanguage,
            children: options.map { option in
                UIAction(title: option, state: option == language ? .on : .off) { [weak self] _ in
                    _ = self?.textView?.inputCoordinator?.setCodeLanguage(blockID: blockID, language: option)
                }
            })
    }

    // MARK: - VoiceOver Headings rotor

    /// Every non-empty heading's text range in storage, in document order,
    /// except those folded away (VoiceOver never reaches folded content).
    /// Headings carry `accessibilityTextHeadingLevel`, so VoiceOver also
    /// announces the level when it reads them.
    func headingRanges() -> [NSRange] {
        guard let storage = textView?.textStorage else { return [] }
        var ranges: [NSRange] = []
        // One run per block (its id); the last character is its separator.
        storage.enumerateAttribute(.nativeBlockID, in: NSRange(location: 0, length: storage.length)) { id, range, _ in
            guard id != nil, range.length > 1, surface?.isHidden(atUTF16: range.location) != true,
                storage.attribute(.accessibilityTextHeadingLevel, at: range.location, effectiveRange: nil) != nil
            else { return }
            ranges.append(NSRange(location: range.location, length: range.length - 1))
        }
        return ranges
    }

    /// The system Headings rotor over the text view: each item is a heading's
    /// text range, searched from the current item (or the caret).
    lazy var headingRotor = UIAccessibilityCustomRotor(systemType: .heading) { [weak self] predicate in
        guard let self, let textView = self.textView else { return nil }
        let headings = self.headingRanges()
        let forward = predicate.searchDirection == .next
        let current = predicate.currentItem.targetRange.map {
            textView.offset(from: textView.beginningOfDocument, to: $0.start)
        }
        let target =
            forward
            ? headings.first { $0.location > (current ?? -1) }
            : headings.last { $0.location < (current ?? Int.max) }
        guard let target, let start = textView.position(from: textView.beginningOfDocument, offset: target.location),
            let end = textView.position(from: start, offset: target.length),
            let range = textView.textRange(from: start, to: end)
        else { return nil }
        return UIAccessibilityCustomRotorItemResult(targetElement: textView, targetRange: range)
    }

    // MARK: - UIGestureRecognizerDelegate (inline chip taps)

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let textView else { return true }
        let location = gestureRecognizer.location(in: textView)
        if gestureRecognizer === textView.chipTapRecognizer {
            return textView.chipTapShouldBegin(at: location)
        }
        if gestureRecognizer === textView.editTapRecognizer {
            return textView.editTapShouldBegin(at: location)
        }
        if gestureRecognizer === textView.editDoubleTapRecognizer {
            return textView.editDoubleTapShouldBegin(at: location)
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let textView else { return false }
        let isNativeTap =
            gestureRecognizer === textView.chipTapRecognizer
            || gestureRecognizer === textView.editTapRecognizer
            || gestureRecognizer === textView.editDoubleTapRecognizer
        guard isNativeTap else { return false }
        if otherGestureRecognizer is UIPanGestureRecognizer || otherGestureRecognizer is UILongPressGestureRecognizer {
            return false
        }
        return otherGestureRecognizer.view === textView
            || (otherGestureRecognizer.view?.isDescendant(of: textView) == true)
    }
}

/// Keeps the code-language chip's compact visual frame while expanding its hit
/// area to at least 44×44 pt centred on its bounds.
private final class CodeLanguageButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let dx = max(0, (DocsSpacing.rowMinHeight - bounds.width) / 2)
        let dy = max(0, (DocsSpacing.rowMinHeight - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }
}
