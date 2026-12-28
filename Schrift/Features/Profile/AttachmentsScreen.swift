import SwiftUI

/// Every file attached to a document this device has cached, grouped by
/// document. Opened from Profile.
///
/// The rows are the editor's own `AttachmentCardView`, so a file downloads,
/// previews and fails exactly as it does inside its document, sharing the one
/// app-scoped `AttachmentLoader` cache. Every card is its own row of one flat
/// `LazyVStack` — never nested in a per-document `ListSection`, whose plain
/// `VStack` would realize (and start downloading) a whole document's cards at
/// once — so only cards scrolled into view ask for bytes.
struct AttachmentsScreen: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    @Bindable var viewModel: AttachmentsViewModel
    var isOffline: Bool = false
    /// `SessionStore.signInGeneration`: a re-login, which this screen survives, re-reads the
    /// list for the account now signed in.
    var signInGeneration: Int = 0
    /// Opens the page a group's name was tapped for.
    var onOpenDocument: (Document) -> Void = { _ in }

    @State private var toastMessage: ToastMessage?
    /// Cancelled when the screen goes away, or another name is tapped, so only the last tap opens a page.
    @State private var opening: Task<Void, Never>?

    var body: some View {
        Group {
            if viewModel.hasLoaded && viewModel.groups.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text(loc[.attachments_empty_title])
                    } icon: {
                        MaterialSymbol(.description, size: 44)
                    }
                } description: {
                    Text(loc[.attachments_empty_body])
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // Every body on the device is read first, which takes a moment.
                        if !viewModel.hasLoaded, viewModel.rows.isEmpty { SkeletonList() }
                        ForEach(viewModel.rows) { row in
                            switch row {
                            case .header(let documentID, let title, let isFirst):
                                header(documentID: documentID, title: title, isFirst: isFirst)
                            case .file(_, let display):
                                AttachmentCardView(display: display, isOffline: isOffline, fontStyle: .interface)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, DocsSpacing.space3xs)
                            }
                        }
                    }
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.top, DocsSpacing.space3xs)
                    .padding(.bottom, DocsSpacing.spaceMD)
                    .chromeColumn()
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.surfacePage)
        .navigationTitle(loc[.profile_attachments])
        .navigationBarTitleDisplayMode(.inline)
        // Re-read on every appearance: documents opened since the last visit
        // add to the cache. The read is local but not cheap (every cached body is
        // decoded and parsed), so the view model does it off the main actor.
        .task(id: signInGeneration) { await viewModel.load() }
        .onDisappear { opening?.cancel() }
        .toast($toastMessage)
    }

    /// A group's header: the page's own title, and the way into it.
    private func header(documentID: UUID, title: String?, isFirst: Bool) -> some View {
        Button {
            opening?.cancel()
            opening = Task {
                if let page = await viewModel.page(for: documentID) {
                    onOpenDocument(page)
                } else if !Task.isCancelled, let errorKey = viewModel.openErrorKey {
                    toastMessage = ToastMessage(loc[errorKey])
                }
            }
        } label: {
            HStack(spacing: DocsSpacing.space3xs) {
                Text(attachmentGroupTitle(title) ?? loc[.common_untitled])
                    .font(DocsFont.footnote.weight(.semibold))
                    .foregroundStyle(theme.colors.textTertiary)
                    .multilineTextAlignment(.leading)
                MaterialSymbol(.chevron_right, size: 14)
                    .foregroundStyle(theme.colors.gray300)
            }
            .frame(minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The 44pt target brings its own space above and below the text.
        .padding(.top, isFirst ? 0 : DocsSpacing.spaceBase)
        .accessibilityAddTraits(.isHeader)
    }
}

#Preview {
    NavigationStack {
        AttachmentsScreen(viewModel: AttachmentsViewModel(serverOrigin: "https://docs.llun.dev"))
    }
    .environment(LocalizationStore())
    .environment(AttachmentLoader.inert())
}
