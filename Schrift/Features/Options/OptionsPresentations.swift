import SwiftUI

/// The version-history, move, delete-confirmation and duplicate-confirmation presentations the
/// Options sheet and the Mac toolbar menu both drive. Which actions each surface offers comes
/// from `optionsActions`; this type only holds the presentations they open.
@MainActor
@Observable
final class OptionsPresentations {
    var isPresentingVersionHistory = false {
        didSet { if !isPresentingVersionHistory { versionHistoryViewModel.close() } }
    }
    var isPresentingMove = false
    var isConfirmingDelete = false
    /// Only a page with sub-pages asks: one without them is copied on the tap.
    var isConfirmingDuplicate = false

    let versionHistoryViewModel: VersionHistoryViewModel
    let moveViewModel: MoveDocumentViewModel
    let serverOrigin: String

    init(
        client: DocsAPIClient,
        documentID: UUID,
        serverOrigin: String,
        saveCoordinator: DocumentSaveCoordinator?,
        signedInUser: SignedInUserStore,
        availability: OnlineAvailability
    ) {
        self.serverOrigin = serverOrigin
        self.versionHistoryViewModel = VersionHistoryViewModel(
            client: client, documentID: documentID, saveCoordinator: saveCoordinator,
            signedInUser: signedInUser, availability: availability)
        // No `row:` — the editor holds an id and a title, not the `Document` a list draws. The
        // move still lands; the destination picks the document up on its next fetch.
        self.moveViewModel = MoveDocumentViewModel(
            client: client, documentID: documentID, saveCoordinator: saveCoordinator,
            signedInUser: signedInUser, availability: availability)
    }
}

/// Applies the three presentations `OptionsPresentations` drives. Shared by the Options sheet
/// and the Mac toolbar menu so the delete confirmation and the two sheets stay identical.
@MainActor
struct OptionsPresentationsModifier: ViewModifier {
    let presentations: OptionsPresentations
    let viewModel: OptionsViewModel
    let availability: OnlineAvailability
    /// Called after a delete lands, with `queued` true when it was queued rather than made.
    let onDeleted: @MainActor (Bool) -> Void
    /// Called after a move lands, so a presenter with its own sheet can close behind it.
    var onMoved: (@MainActor () -> Void)? = nil
    /// The page's title, for the old version on screen.
    var title = ""
    /// Called once the server has put an old version back, so the presenter can close and show it,
    /// with what undoes that.
    var onRestored: (@MainActor (@escaping UndoRestore) -> Void)? = nil
    /// Called with the copy the server made, so the presenter can close and open it.
    var onDuplicated: (@MainActor (Document) -> Void)? = nil
    /// Called when a delete fails, for a presenter with no inline error slot (the Mac menu).
    var onError: (@MainActor (L10nKey) -> Void)? = nil
    /// Holds a presentation back while the outline is on screen, as the shell does for its own.
    var gate: (@MainActor (Binding<Bool>) -> Binding<Bool>)? = nil

    @Environment(LocalizationStore.self) private var loc

    func body(content: Content) -> some View {
        content
            // A system alert, not an action sheet: a destructive confirm with one verb.
            .alert(loc[.options_delete_confirm_title], isPresented: isConfirmingDelete) {
                Button(loc[.common_cancel], role: .cancel) {}
                Button(loc[.options_delete], role: .destructive) {
                    Task {
                        await viewModel.delete()
                        if viewModel.didDelete {
                            onDeleted(viewModel.didQueueDelete)
                        } else if let errorKey = viewModel.errorKey {
                            onError?(errorKey)
                        }
                    }
                }
            } message: {
                // Only when there is something extra to lose, so it can't become chrome the user
                // learns to skip past. The same pure pick `DeleteConfirmationAlert` makes, so
                // every screen words it identically.
                if let key = deleteConfirmationMessageKey(
                    hasLocalSubpages: viewModel.hasLocalSubpages,
                    hasServerSubpages: viewModel.hasServerSubpages
                ) {
                    Text(loc[key])
                }
            }
            .alert(loc[.options_duplicate_confirm_title], isPresented: isConfirmingDuplicate) {
                Button(loc[.options_duplicate_with_subpages]) { duplicate(withDescendants: true) }
                Button(loc[.options_duplicate_this_page]) { duplicate(withDescendants: false) }
                Button(loc[.common_cancel], role: .cancel) {}
            } message: {
                Text(loc[.options_duplicate_confirm_message])
            }
            .onChange(of: availability.token) { _, _ in
                if availability.isOffline {
                    presentations.isPresentingVersionHistory = false
                    presentations.isConfirmingDuplicate = false
                }
            }
            .sheet(isPresented: isPresentingVersionHistory) {
                VersionHistorySheetView(
                    viewModel: presentations.versionHistoryViewModel, title: title,
                    serverOrigin: presentations.serverOrigin,
                    canRestore: viewModel.abilities?.update == true && !presentations.versionHistoryViewModel.isReader,
                    onRestored: { undo in
                        presentations.isPresentingVersionHistory = false
                        onRestored?(undo)
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environment(loc)
            }
            .sheet(isPresented: isPresentingMove) {
                MoveDocumentSheetView(viewModel: presentations.moveViewModel, onMoved: onMoved)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .environment(loc)
            }
    }

    private var isPresentingVersionHistory: Binding<Bool> {
        gated(
            Binding(
                get: { presentations.isPresentingVersionHistory },
                set: { presentations.isPresentingVersionHistory = $0 }))
    }

    private var isPresentingMove: Binding<Bool> {
        gated(Binding(get: { presentations.isPresentingMove }, set: { presentations.isPresentingMove = $0 }))
    }

    private func duplicate(withDescendants: Bool) {
        Task {
            await viewModel.duplicate(withDescendants: withDescendants, isOffline: availability.isOffline)
            if let copy = viewModel.duplicatedDocument {
                onDuplicated?(copy)
            } else if let errorKey = viewModel.errorKey {
                onError?(errorKey)
            }
        }
    }

    private var isConfirmingDuplicate: Binding<Bool> {
        gated(
            Binding(
                get: { presentations.isConfirmingDuplicate },
                set: { presentations.isConfirmingDuplicate = $0 }))
    }

    private var isConfirmingDelete: Binding<Bool> {
        gated(Binding(get: { presentations.isConfirmingDelete }, set: { presentations.isConfirmingDelete = $0 }))
    }

    private func gated(_ binding: Binding<Bool>) -> Binding<Bool> {
        gate?(binding) ?? binding
    }
}
