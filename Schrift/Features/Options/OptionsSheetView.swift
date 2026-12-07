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
    /// Called once the deletion has been made **or queued**, with `queued: true` for the
    /// latter. The presenter needs the distinction: a completed delete purges every local
    /// copy, while a queued one must leave the draft and the record alone — they are what the
    /// undo restores.
    var onDeleted: ((_ queued: Bool) -> Void)? = nil
    /// Called when the link reached the pasteboard, so the presenter can
    /// confirm it after this sheet closes.
    var onLinkCopied: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(LocalizationStore.self) private var loc
    @State private var presentations: OptionsPresentations

    init(
        viewModel: OptionsViewModel,
        client: DocsAPIClient,
        documentID: UUID,
        serverHost: String,
        shareURL: URL?,
        saveCoordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        availability: OnlineAvailability = OnlineAvailability(),
        onLinkCopied: (() -> Void)? = nil,
        onShare: (() -> Void)? = nil,
        onOutline: (() -> Void)? = nil,
        onDeleted: ((_ queued: Bool) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.availability = availability
        self.shareURL = shareURL
        self.onLinkCopied = onLinkCopied
        self.onShare = onShare
        self.onOutline = onOutline
        self.onDeleted = onDeleted
        _presentations = State(
            initialValue: OptionsPresentations(
                client: client, documentID: documentID, serverHost: serverHost,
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.bottom, DocsSpacing.spaceXS)
            }

            ScrollView {
                VStack(spacing: 0) {
                    // About the open document rather than its server copy, so it is offered for a
                    // local document too.
                    if onOutline != nil {
                        ListRow(
                            icon: .subject, title: loc[.outline_title], showsChevron: true,
                            action: {
                                onOutline?()
                                dismiss()
                            })
                    }

                    // Everything above Delete addresses the *server's* copy, and a document
                    // created on this device has none: Pin POSTs to `…/favorite/` and 404s,
                    // Copy link yields a URL nobody can open (and says "Link copied" about
                    // it), Share lists accesses that do not exist, and Version history asks
                    // for versions of an id the server has never seen. The toolbar already
                    // drops Share for these; this sheet is the other way in, and would put
                    // all four back.
                    //
                    // Delete stays, and is exactly what a local document needs — it is the
                    // only way to throw one away.
                    if !viewModel.isLocalDocument {
                        ListRow(
                            icon: .push_pin,
                            title: viewModel.isFavorite ? loc[.options_unpin] : loc[.options_pin],
                            value: viewModel.isFavorite ? loc[.options_pinned] : nil,
                            action: { Task { await viewModel.toggleFavorite(isOffline: availability.isOffline) } }
                        )

                        ListRow(icon: .link, title: loc[.options_copy_link], action: { copyLink() })

                        if onShare != nil && !availability.isOffline {
                            ListRow(
                                icon: .group, title: loc[.options_share], showsChevron: true,
                                action: {
                                    guard !availability.isOffline else { return }
                                    onShare?()
                                    dismiss()
                                })
                        }

                        ListRow(
                            icon: .history, title: loc[.versions_title],
                            subtitle: availability.isOffline ? loc[.versions_offline_explanation] : nil,
                            showsChevron: !availability.isOffline,
                            action: {
                                guard !availability.isOffline else { return }
                                presentations.isPresentingVersionHistory = true
                            }
                        )
                        .disabled(availability.isOffline)
                        .accessibilityHint(availability.isOffline ? loc[.versions_offline_explanation] : "")
                    }

                    // **Outside** the block above, like Delete: a locally-created document can
                    // be moved, because its move is a re-parenting of the pending record on
                    // this device rather than a request the server would 404.
                    ListRow(
                        icon: .account_tree, title: loc[.options_move], showsChevron: true,
                        action: { presentations.isPresentingMove = true })

                    ListRow(
                        icon: .delete, title: loc[.options_delete_document], isDestructive: true,
                        action: { presentations.isConfirmingDelete = true })
                }
            }
        }
        .background(theme.colors.surfacePage)
        .modifier(
            OptionsPresentationsModifier(
                presentations: presentations,
                viewModel: viewModel,
                availability: availability,
                onDeleted: { queued in
                    dismiss()
                    onDeleted?(queued)
                },
                onMoved: { dismiss() }
            ))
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
        serverHost: "docs.llun.dev",
        shareURL: URL(string: "https://docs.llun.dev/docs/abc/")
    )
    .environment(LocalizationStore())
}
