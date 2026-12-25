import SwiftUI
import UIKit

/// Focused editor for a `mathBlock`, `diagram`, or inline `<math>` chip (PR14).
/// Attaches a scoped `NativeEditorSession` over the node's own `YXmlText` so live
/// Yjs merges, shared undo/redo, cursor adapters, and provisional IME recovery
/// work through the same replica machinery as the document.
@MainActor
final class NativeSourceEditorViewController: UIViewController {
    let document: NativeEditorSession
    let request: NativeSourceRequest
    var labels = NativeEditorLabels()
    var doneTitle: String = Strings_en.table[.editor_action_done] ?? "Done"
    var goneTitle: String = Strings_en.table[.native_editor_source_gone] ?? "This source is no longer in the document."
    var contentSize: UIContentSizeCategory?
    var legibilityWeight: UILegibilityWeight?
    /// The display theme: the source's own text and page read it, not the system's white/black,
    /// which only White's palette happens to match.
    var theme: AppTheme = .white {
        didSet {
            guard theme != oldValue else { return }
            applyTheme()
        }
    }
    var onClose: (() -> Void)?
    /// The notice's title (the app's localized strings; English in tests).
    var text: (L10nKey) -> String = { Strings_en.table[$0] ?? "" }

    private(set) var sourceSession: NativeEditorSession?
    private(set) var isLoaded = false
    private(set) var isGone = false
    private var loadStarted = false
    private var isClosed = false
    private var appliedPresentation: NativeTextPresentation?

    private let goneLabel = UILabel()
    /// A refusal of the source's own input, above the keyboard.
    private var noticeHost: UIHostingController<SourceNotice>?
    var noticeHostView: UIView? { noticeHost?.view }

    init(document: NativeEditorSession, request: NativeSourceRequest) {
        self.document = document
        self.request = request
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let escape = UIKeyCommand(
            input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(dismissFromKeyCommand))
        let done = UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(dismissFromKeyCommand))
        escape.wantsPriorityOverSystemBehavior = true
        done.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [escape, done]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyTheme()
        // Light/dark is a redraw of the same page; the theme's own change comes through `theme`.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (controller: NativeSourceEditorViewController, _) in
            controller.applyTheme()
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) {
            (controller: NativeSourceEditorViewController, _) in
            controller.updatePresentation()
        }
        view.accessibilityIdentifier = "nativeEditor.source"
        if case .inlineMath = request {
            title = labels.mathSource
        }
        let doneButton = UIBarButtonItem(
            title: doneTitle,
            primaryAction: UIAction { [weak self] _ in self?.close() })
        doneButton.accessibilityIdentifier = "nativeEditor.source.done"
        navigationItem.rightBarButtonItem = doneButton

        goneLabel.translatesAutoresizingMaskIntoConstraints = false
        goneLabel.text = goneTitle
        goneLabel.textColor = themeColor(\.textSecondary)
        goneLabel.font = .preferredFont(forTextStyle: .body)
        goneLabel.adjustsFontForContentSizeCategory = true
        goneLabel.numberOfLines = 0
        goneLabel.textAlignment = .center
        goneLabel.accessibilityIdentifier = "nativeEditor.source.gone"
        goneLabel.isHidden = true
        view.addSubview(goneLabel)
        NSLayoutConstraint.activate([
            goneLabel.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            goneLabel.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            goneLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        let notice = UIHostingController(rootView: SourceNotice(text: "", theme: theme))
        notice.sizingOptions = .intrinsicContentSize
        notice.view.backgroundColor = .clear
        notice.view.isOpaque = false
        notice.view.translatesAutoresizingMaskIntoConstraints = false
        notice.view.isHidden = true
        addChild(notice)
        view.addSubview(notice.view)
        notice.didMove(toParent: self)
        NSLayoutConstraint.activate([
            notice.view.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            notice.view.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            // shortcut: the notice covers the last line of source while it shows; give it its own
            // inset when the source view grows a bottom bar to sit above.
            notice.view.bottomAnchor.constraint(
                equalTo: view.keyboardLayoutGuide.topAnchor, constant: -DocsSpacing.spaceXS),
        ])
        noticeHost = notice

        Task { await load() }
    }

    /// The source input's refusals, as the document and a column show theirs.
    private func observeNotice() {
        guard let input = sourceSession?.input, !isClosed else {
            showNotice(nil)
            return
        }
        withObservationTracking {
            showNotice(input.noticeKey)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeNotice() }
        }
    }

    private func showNotice(_ key: L10nKey?) {
        guard let noticeHost else { return }
        guard let key else {
            noticeHost.view.isHidden = true
            return
        }
        noticeHost.rootView = SourceNotice(text: text(key), theme: theme)
        noticeHost.view.isHidden = false
        noticeHost.view.invalidateIntrinsicContentSize()
    }

    func load() async {
        guard !loadStarted else { return }
        loadStarted = true
        guard let session = await document.openSource(request) else {
            guard !isClosed else { return }
            showGone()
            isLoaded = true
            return
        }
        guard !isClosed else {
            session.close()
            return
        }
        sourceSession = session
        applyTheme()
        if let kind = session.source {
            title = NativeSourcePreview.editorTitle(for: kind, labels: labels)
        }
        session.input?.onExit = { [weak self] in self?.close() }
        session.input?.onDone = { [weak self] in self?.close() }
        session.onApplied = { [weak self] _ in self?.handleDelivery() }

        let textView = session.textView
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        view.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        updatePresentation()
        observeNotice()

        if textView.isEditable {
            let end = session.surface.rangeIndex.entries.first.map { NSMaxRange($0.textRange) } ?? 0
            // Avoid synchronous full-document TextKit layout down to the tail on very large source blocks.
            let location = end > NativeInlineObject.maxMathUTF16 ? 0 : end
            textView.selectedRange = NSRange(location: location, length: 0)
            session.input?.textViewDidChangeSelection(textView)
            _ = textView.becomeFirstResponder()
        } else {
            _ = becomeFirstResponder()
        }
        isLoaded = true
    }

    /// The page and the source's own text follow the theme and the current appearance.
    private func applyTheme() {
        guard isViewLoaded else { return }
        view.backgroundColor = themeColor(\.surfacePage)
        goneLabel.textColor = themeColor(\.textSecondary)
        sourceSession?.textView.blockControls.theme = theme
        // The notice draws on the page's theme too.
        showNotice(sourceSession?.input?.noticeKey)
    }

    /// A token's colour for this view, resolved for its current interface style.
    private func themeColor(_ role: KeyPath<DocsColors, Color>) -> UIColor {
        UIColor(DocsColors(theme: theme)[keyPath: role]).resolvedColor(with: traitCollection)
    }

    func updatePresentation() {
        navigationItem.rightBarButtonItem?.title = doneTitle
        goneLabel.text = goneTitle
        applyTheme()
        guard let session = sourceSession else { return }
        if let kind = session.source {
            title = NativeSourcePreview.editorTitle(for: kind, labels: labels)
        }
        session.textView.blockControls.labels = labels
        let category = contentSize ?? view.traitCollection.preferredContentSizeCategory
        let weight = legibilityWeight ?? view.traitCollection.legibilityWeight
        updateTextInset(for: category)
        let presentation = NativeTextPresentation(contentSize: category, legibilityWeight: weight, labels: labels)
        guard appliedPresentation != presentation else { return }
        appliedPresentation = presentation
        session.surface.updatePresentation(traits: presentation.traits, labels: labels)
    }

    /// A `mathBlock`/`diagram` source is a code block whose header row (where
    /// its language control would sit) is drawn above the first line; without
    /// that much padding the row is clipped under the navigation bar.
    private func updateTextInset(for category: UIContentSizeCategory) {
        guard let session = sourceSession else { return }
        let header =
            session.source == .inlineMath
            ? 0
            : UIFontMetrics(forTextStyle: .body).scaledValue(
                for: NativeBlockMetrics.codeHeaderHeight,
                compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        let inset = UIEdgeInsets(
            top: DocsSpacing.spaceBase + header, left: DocsSpacing.gutter, bottom: DocsSpacing.spaceBase,
            right: DocsSpacing.gutter)
        if session.textView.textContainerInset != inset { session.textView.textContainerInset = inset }
    }

    private func showGone() {
        isGone = true
        goneLabel.isHidden = false
        _ = becomeFirstResponder()
    }

    private func handleDelivery() {
        guard !isClosed, let sourceSession else { return }
        if sourceSession.surface.blocks.isEmpty, sourceSession.input?.compositionOwnsView != true {
            close()
        }
    }

    @objc private func dismissFromKeyCommand() {
        close()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        if let sourceSession {
            // Resign before closing so `textViewDidEndEditing` flushes any
            // unconfirmed IME composition into `provisional.json` recovery.
            sourceSession.textView.resignFirstResponder()
            if sourceSession.input?.composition.isActive == true {
                sourceSession.input?.textViewDidEndEditing(sourceSession.textView)
            }
            sourceSession.close()
            self.sourceSession = nil
        }
        if let onClose {
            onClose()
        } else if !isBeingDismissed, navigationController?.isBeingDismissed != true {
            dismiss(animated: true)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !isClosed, isBeingDismissed || navigationController?.isBeingDismissed == true else { return }
        close()
    }
}

/// The source editor's notice, drawn on the page's theme.
private struct SourceNotice: View {
    let text: String
    let theme: AppTheme

    var body: some View {
        NativeEditorNotice(text: text)
            .environment(\.docsTheme, theme)
    }
}

/// SwiftUI wrapper presenting `NativeSourceEditorViewController` in a navigation controller.
struct NativeSourceEditorScreen: UIViewControllerRepresentable {
    let document: NativeEditorSession
    let request: NativeSourceRequest
    let labels: NativeEditorLabels
    let doneTitle: String
    let goneTitle: String
    var contentSize: UIContentSizeCategory = .large
    let text: (L10nKey) -> String
    let onClose: () -> Void
    @Environment(\.docsTheme) private var theme
    @Environment(\.legibilityWeight) private var legibilityWeight

    func makeUIViewController(context: Context) -> UINavigationController {
        let editor = NativeSourceEditorViewController(document: document, request: request)
        editor.labels = labels
        editor.theme = theme
        editor.doneTitle = doneTitle
        editor.goneTitle = goneTitle
        editor.contentSize = contentSize
        editor.legibilityWeight = uiLegibilityWeight(for: legibilityWeight)
        editor.text = text
        editor.onClose = onClose
        return UINavigationController(rootViewController: editor)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {
        guard let editor = controller.topViewController as? NativeSourceEditorViewController else { return }
        editor.labels = labels
        editor.theme = theme
        editor.doneTitle = doneTitle
        editor.goneTitle = goneTitle
        editor.contentSize = contentSize
        editor.legibilityWeight = uiLegibilityWeight(for: legibilityWeight)
        editor.text = text
        editor.onClose = onClose
        editor.updatePresentation()
    }
}
