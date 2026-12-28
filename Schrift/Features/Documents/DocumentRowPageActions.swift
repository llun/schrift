import SwiftUI

/// Copy link and Duplicate for a document row's menu, in the order they sit there: after Pin,
/// before Move. Menu only, since a swipe strip has no room for them.
///
/// The server answers both, so a page made here and not sent yet has neither, and Duplicate goes
/// while offline, as Move does.
@MainActor
func documentRowPageActions(
    for document: Document, isLocalDocument: Bool, isOffline: Bool, copyLinkLabel: String, duplicateLabel: String,
    onCopyLink: @escaping () -> Void, onDuplicate: @escaping () -> Void
) -> [SwipeRevealAction] {
    guard !isLocalDocument else { return [] }
    var actions = [
        SwipeRevealAction(id: "copyLink", icon: .link, label: copyLinkLabel, isMenuOnly: true, handler: onCopyLink)
    ]
    if document.abilities.duplicate && !isOffline {
        actions.append(
            SwipeRevealAction(
                id: "duplicate", icon: .content_copy, label: duplicateLabel, isMenuOnly: true, handler: onDuplicate))
    }
    return actions
}

/// What a screen that lists documents holds to run those two: the copy itself is
/// `OptionsViewModel.duplicate`, the one the page's own Options runs.
@MainActor
@Observable
final class DocumentRowPageActions {
    var toastMessage: ToastMessage?
    fileprivate(set) var awaitingAnswer: OptionsViewModel?
    private(set) var isDuplicating = false
    fileprivate(set) var copy: Document?
    /// False once the person opened something else while the server copied.
    fileprivate(set) var opensCopy = true

    func menu(
        for document: Document, client: DocsAPIClient, serverOrigin: String,
        saveCoordinator: DocumentSaveCoordinator?, signedInUser: SignedInUserStore,
        availability: OnlineAvailability, hasServerSubpages: Bool, loc: LocalizationStore
    ) -> [SwipeRevealAction] {
        documentRowPageActions(
            for: document,
            isLocalDocument: DocumentActions(
                client: client, saveCoordinator: saveCoordinator, signedInUser: signedInUser
            ).isLocalDocument(document.id),
            isOffline: availability.isOffline,
            copyLinkLabel: loc[.options_copy_link], duplicateLabel: loc[.options_duplicate],
            onCopyLink: { [weak self] in
                guard let url = documentShareURL(serverOrigin: serverOrigin, documentID: document.id) else { return }
                UIPasteboard.general.string = url.absoluteString
                self?.toastMessage = ToastMessage(loc[.toast_link_copied])
            },
            onDuplicate: { [weak self] in
                guard let self, !isDuplicating else { return }
                let options = OptionsViewModel(
                    client: client, documentID: document.id, isFavorite: document.isFavorite,
                    saveCoordinator: saveCoordinator, signedInUser: signedInUser, pinRow: document,
                    knownServerSubpages: { hasServerSubpages },
                    // The page may be open beside this list, holding edits it has not handed over.
                    flushPendingSave: { saveCoordinator?.openEditorFlushes[document.id]?() })
                if options.asksAboutSubpages {
                    awaitingAnswer = options
                } else {
                    Task {
                        await self.duplicate(
                            options, withDescendants: false, saveCoordinator: saveCoordinator, loc: loc)
                    }
                }
            })
    }

    func duplicate(
        _ options: OptionsViewModel, withDescendants: Bool, saveCoordinator: DocumentSaveCoordinator?,
        loc: LocalizationStore
    ) async {
        guard !isDuplicating else { return }
        isDuplicating = true
        defer { isDuplicating = false }
        opensCopy = true
        toastMessage = ToastMessage(loc[.options_duplicate_in_progress])
        await options.duplicate(withDescendants: withDescendants)
        // The copy first: `errorKey` also answers with an earlier pin of this page that failed.
        if let duplicated = options.duplicatedDocument {
            toastMessage = nil
            // Here and not on screen: the list or page this began on may be gone.
            saveCoordinator?.announceListsOutdatedByLandedSave()
            copy = duplicated
        } else {
            toastMessage = options.errorKey.map { ToastMessage(loc[$0]) }
        }
    }
}

extension View {
    /// The subpages question, the toast, and opening the finished copy, for a screen whose rows
    /// offer `DocumentRowPageActions.menu`. `openDocumentID` is the page open beside a list, and
    /// `gate` holds the question while something else is presented.
    func documentRowPageActions(
        _ actions: DocumentRowPageActions, saveCoordinator: DocumentSaveCoordinator?, openDocumentID: UUID? = nil,
        toastBottomInset: CGFloat = 0, gate: @escaping (Binding<Bool>) -> Binding<Bool> = { $0 },
        onOpen: @escaping (Document) -> Void
    ) -> some View {
        modifier(
            DocumentRowPageActionsPresenter(
                actions: actions, saveCoordinator: saveCoordinator, openDocumentID: openDocumentID,
                toastBottomInset: toastBottomInset, gate: gate, onOpen: onOpen))
    }
}

private struct DocumentRowPageActionsPresenter: ViewModifier {
    @Environment(LocalizationStore.self) private var loc
    @Bindable var actions: DocumentRowPageActions
    let saveCoordinator: DocumentSaveCoordinator?
    let openDocumentID: UUID?
    let toastBottomInset: CGFloat
    let gate: (Binding<Bool>) -> Binding<Bool>
    let onOpen: (Document) -> Void
    @State private var isOnScreen = false

    func body(content: Content) -> some View {
        content
            .alert(
                loc[.options_duplicate_confirm_title],
                isPresented: gate(
                    Binding(
                        get: { actions.awaitingAnswer != nil }, set: { if !$0 { actions.awaitingAnswer = nil } })),
                presenting: actions.awaitingAnswer
            ) { options in
                Button(loc[.options_duplicate_with_subpages]) { duplicate(options, withDescendants: true) }
                Button(loc[.options_duplicate_this_page]) { duplicate(options, withDescendants: false) }
                Button(loc[.common_cancel], role: .cancel) {}
            } message: { _ in
                Text(loc[.options_duplicate_confirm_message])
            }
            .toast($actions.toastMessage, bottomInset: toastBottomInset)
            .onAppear { isOnScreen = true }
            .onDisappear { isOnScreen = false }
            .onChange(of: openDocumentID) { _, _ in actions.opensCopy = false }
            .onChange(of: actions.copy) { _, copy in
                guard let copy else { return }
                actions.copy = nil
                if isOnScreen, actions.opensCopy { onOpen(copy) }
            }
    }

    private func duplicate(_ options: OptionsViewModel, withDescendants: Bool) {
        Task {
            await actions.duplicate(
                options, withDescendants: withDescendants, saveCoordinator: saveCoordinator, loc: loc)
        }
    }
}
