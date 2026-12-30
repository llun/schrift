import SwiftUI

struct OptionsSheetView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: OptionsViewModel
    let shareURL: URL?
    let availability: OnlineAvailability
    var onShare: (() -> Void)? = nil
    /// Opens the "In this document" outline. The presenter shows it once this sheet has
    /// dismissed — two sheets are never up at once — so the row dismisses after calling it.
    var onOutline: (() -> Void)? = nil
    /// The same, with find's keyboard up.
    var onFind: (() -> Void)? = nil
    /// Whether completed checklist items are hidden; nil on a page with none to hide.
    var hidesCompleted: Binding<Bool>? = nil
    /// Called once the deletion has been made **or queued**, with `queued: true` for the
    /// latter. The presenter needs the distinction: a completed delete purges every local
    /// copy, while a queued one must leave the draft and the record alone — they are what the
    /// undo restores.
    var onDeleted: ((_ queued: Bool) -> Void)? = nil
    /// Called when the link reached the pasteboard, so the presenter can
    /// confirm it after this sheet closes.
    var onLinkCopied: (() -> Void)? = nil
    /// The page's title, for an old version on screen.
    var title = ""
    /// Called once the server has put an old version back, with what undoes that.
    var onVersionRestored: (@MainActor (@escaping UndoRestore) -> Void)? = nil
    /// Called with the copy the server made, so the presenter opens it once this sheet closes.
    var onDuplicated: (@MainActor (Document) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(LocalizationStore.self) private var loc
    @State private var presentations: OptionsPresentations

    init(
        viewModel: OptionsViewModel,
        client: DocsAPIClient,
        documentID: UUID,
        serverOrigin: String,
        shareURL: URL?,
        saveCoordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        availability: OnlineAvailability = OnlineAvailability(),
        onLinkCopied: (() -> Void)? = nil,
        onDuplicated: (@MainActor (Document) -> Void)? = nil,
        title: String = "",
        onVersionRestored: (@MainActor (@escaping UndoRestore) -> Void)? = nil,
        onShare: (() -> Void)? = nil,
        onOutline: (() -> Void)? = nil,
        onFind: (() -> Void)? = nil,
        hidesCompleted: Binding<Bool>? = nil,
        onDeleted: ((_ queued: Bool) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.availability = availability
        self.shareURL = shareURL
        self.onLinkCopied = onLinkCopied
        self.onDuplicated = onDuplicated
        self.title = title
        self.onVersionRestored = onVersionRestored
        self.onShare = onShare
        self.onOutline = onOutline
        self.onFind = onFind
        self.hidesCompleted = hidesCompleted
        self.onDeleted = onDeleted
        _presentations = State(
            initialValue: OptionsPresentations(
                client: client, documentID: documentID, serverOrigin: serverOrigin,
                saveCoordinator: saveCoordinator, signedInUser: signedInUser, availability: availability))
    }

    var body: some View {
        // A flat, boxless list (handoff `OptionsSheet`): a pinned `SheetHeader`
        // over `ListRow`s drawn directly on the page surface — no `ListSection`
        // card and no inter-row divider.
        VStack(spacing: 0) {
            SheetHeader(title: loc[.options_title], closeLabel: loc[.common_close], onClose: { dismiss() })

            if let errorKey = viewModel.errorKey {
                Text(loc[errorKey])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.danger)
                    .announcedToVoiceOver(loc[errorKey], repeatInterval: 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.bottom, DocsSpacing.spaceXS)
            }

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(
                        optionsActions(
                            isLocalDocument: viewModel.isLocalDocument,
                            isOffline: availability.isOffline,
                            canOpenOutline: onOutline != nil,
                            canShare: onShare != nil,
                            abilities: viewModel.abilities,
                            offersHideCompleted: hidesCompleted != nil),
                        id: \.kind
                    ) { action in
                        row(for: action)
                    }
                }
            }
        }
        .background(theme.colors.surfacePage)
        .presentationBackground(theme.colors.surfacePage)
        .modifier(
            OptionsPresentationsModifier(
                presentations: presentations,
                viewModel: viewModel,
                availability: availability,
                onDeleted: { queued in
                    dismiss()
                    onDeleted?(queued)
                },
                onMoved: { dismiss() },
                title: title,
                onRestored: { undo in
                    dismiss()
                    onVersionRestored?(undo)
                },
                onDuplicated: { copy in
                    dismiss()
                    onDuplicated?(copy)
                }
            ))
    }

    @ViewBuilder
    private func row(for action: OptionsAction) -> some View {
        switch action.kind {
        case .outline:
            ListRow(
                icon: .subject, title: loc[.outline_title], showsChevron: true,
                action: {
                    onOutline?()
                    dismiss()
                })
        case .findInPage:
            ListRow(
                icon: .search, title: loc[.outline_find_placeholder],
                action: {
                    onFind?()
                    dismiss()
                })
        case .hideCompleted:
            ListRow(
                icon: .checklist,
                title: loc[
                    hidesCompleted?.wrappedValue == true
                        ? .editor_checklist_show_completed : .editor_checklist_hide_completed],
                action: {
                    hidesCompleted?.wrappedValue.toggle()
                    dismiss()
                })
        case .pin:
            ListRow(
                icon: .push_pin,
                title: viewModel.isFavorite ? loc[.options_unpin] : loc[.options_pin],
                value: viewModel.isFavorite ? loc[.options_pinned] : nil,
                action: { Task { await viewModel.toggleFavorite(isOffline: availability.isOffline) } }
            )
        case .copyLink:
            ListRow(icon: .link, title: loc[.options_copy_link], action: { copyLink() })
        case .shareLink:
            if let shareURL {
                ShareLink(item: shareURL) {
                    ListRow(icon: .share, title: loc[.options_share_link])
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        case .share:
            ListRow(
                icon: .group, title: loc[.options_share], showsChevron: true,
                action: {
                    guard !availability.isOffline else { return }
                    onShare?()
                    dismiss()
                })
        case .versionHistory:
            ListRow(
                icon: .history, title: loc[.versions_title],
                subtitle: availability.isOffline ? loc[.versions_offline_explanation] : nil,
                showsChevron: !availability.isOffline,
                action: {
                    guard !availability.isOffline else { return }
                    presentations.isPresentingVersionHistory = true
                }
            )
            .disabled(!action.isEnabled)
            .accessibilityHint(availability.isOffline ? loc[.versions_offline_explanation] : "")
        case .move:
            ListRow(
                icon: .account_tree, title: loc[.options_move],
                subtitle: action.isEnabled ? nil : loc[.move_offline_explanation],
                showsChevron: action.isEnabled,
                action: { presentations.isPresentingMove = true }
            )
            .disabled(!action.isEnabled)
            .accessibilityHint(action.isEnabled ? "" : loc[.move_offline_explanation])
        case .duplicate:
            ListRow(
                icon: .content_copy, title: loc[.options_duplicate],
                subtitle: action.isEnabled ? nil : loc[.options_duplicate_offline_explanation],
                value: viewModel.isDuplicating ? loc[.options_duplicate_in_progress] : nil,
                action: { requestDuplicate() }
            )
            .disabled(!action.isEnabled || viewModel.isDuplicating)
            .accessibilityHint(action.isEnabled ? "" : loc[.options_duplicate_offline_explanation])
        case .delete:
            ListRow(
                icon: .delete, title: loc[.options_delete_document], isDestructive: true,
                action: { presentations.isConfirmingDelete = true })
        }
    }

    /// A page with sub-pages asks which of them to take; one without them is copied on the tap.
    private func requestDuplicate() {
        guard !viewModel.isDuplicating else { return }
        if viewModel.asksAboutSubpages {
            presentations.isConfirmingDuplicate = true
            return
        }
        Task {
            await viewModel.duplicate(withDescendants: false, isOffline: availability.isOffline)
            // A failure stays here, in the sheet's own error slot, so the row is still there to
            // try again.
            if let copy = viewModel.duplicatedDocument {
                dismiss()
                onDuplicated?(copy)
            }
        }
    }

    private func copyLink() {
        if let shareURL {
            UIPasteboard.general.string = shareURL.absoluteString
            // Reported to the presenter rather than shown here: this sheet is
            // about to dismiss, and a toast inside it would go with it.
            onLinkCopied?()
        }
        dismiss()
    }
}

#Preview {
    let client = DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!)
    let documentID = UUID()
    OptionsSheetView(
        viewModel: OptionsViewModel(client: client, documentID: documentID, isFavorite: false),
        client: client,
        documentID: documentID,
        serverOrigin: "https://docs.llun.dev",
        shareURL: URL(string: "https://docs.llun.dev/docs/abc/")
    )
    .environment(LocalizationStore())
}
