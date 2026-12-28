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
                    knownServerSubpages: { hasServerSubpages })
                if options.asksAboutSubpages {
                    awaitingAnswer = options
                } else {
                    Task { await self.duplicate(options, withDescendants: false, loc: loc) }
                }
            })
    }

    func duplicate(_ options: OptionsViewModel, withDescendants: Bool, loc: LocalizationStore) async {
        guard !isDuplicating else { return }
        isDuplicating = true
        defer { isDuplicating = false }
        toastMessage = ToastMessage(loc[.options_duplicate_in_progress])
        await options.duplicate(withDescendants: withDescendants)
        if let errorKey = options.errorKey {
            toastMessage = ToastMessage(loc[errorKey])
        } else {
            copy = options.duplicatedDocument
        }
    }
}

extension View {
    /// The subpages question, the toast, and opening the finished copy, for a screen whose rows
    /// offer `DocumentRowPageActions.menu`.
    func documentRowPageActions(
        _ actions: DocumentRowPageActions, saveCoordinator: DocumentSaveCoordinator?,
        onOpen: @escaping (Document) -> Void
    ) -> some View {
        modifier(
            DocumentRowPageActionsPresenter(actions: actions, saveCoordinator: saveCoordinator, onOpen: onOpen))
    }
}

private struct DocumentRowPageActionsPresenter: ViewModifier {
    @Environment(LocalizationStore.self) private var loc
    @Bindable var actions: DocumentRowPageActions
    let saveCoordinator: DocumentSaveCoordinator?
    let onOpen: (Document) -> Void
    @State private var isOnScreen = false

    func body(content: Content) -> some View {
        content
            .alert(
                loc[.options_duplicate_confirm_title],
                isPresented: Binding(
                    get: { actions.awaitingAnswer != nil }, set: { if !$0 { actions.awaitingAnswer = nil } }),
                presenting: actions.awaitingAnswer
            ) { options in
                Button(loc[.options_duplicate_with_subpages]) { duplicate(options, withDescendants: true) }
                Button(loc[.options_duplicate_this_page]) { duplicate(options, withDescendants: false) }
                Button(loc[.common_cancel], role: .cancel) {}
            } message: { _ in
                Text(loc[.options_duplicate_confirm_message])
            }
            .toast($actions.toastMessage)
            .onAppear { isOnScreen = true }
            .onDisappear { isOnScreen = false }
            .onChange(of: actions.copy) { _, copy in
                guard let copy else { return }
                actions.copy = nil
                actions.toastMessage = nil
                saveCoordinator?.announceListsOutdatedByLandedSave()
                // The person may have opened something else while the server copied.
                if isOnScreen { onOpen(copy) }
            }
    }

    private func duplicate(_ options: OptionsViewModel, withDescendants: Bool) {
        Task { await actions.duplicate(options, withDescendants: withDescendants, loc: loc) }
    }
}
