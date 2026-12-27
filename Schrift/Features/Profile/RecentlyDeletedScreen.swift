import SwiftUI

/// The pages the server's trash still keeps, newest deletion first, each restorable in one tap.
/// Opened from Profile, under Attachments.
///
/// Nothing here is read from disk: an offline visit says the list needs a connection rather than
/// showing a stale one, so a Restore can never be pressed against a page the server has since
/// dropped for good.
struct RecentlyDeletedScreen: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    @Bindable var viewModel: RecentlyDeletedViewModel
    var isOffline: Bool = false
    /// `SessionStore.signInGeneration`: a re-login, which this screen survives, re-reads the list
    /// for the account now signed in.
    var signInGeneration: Int = 0
    /// Opens a page this device just kept — the restored one, from the toast's own button.
    var onOpenDocument: (Document) -> Void = { _ in }

    @State private var toastMessage: ToastMessage?

    /// Coming back online loads the list a visit without a connection could not.
    private struct LoadKey: Equatable {
        let signInGeneration: Int
        let isOffline: Bool
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DocsSpacing.spaceBase) {
                if let errorKey = viewModel.errorKey {
                    let error = loadErrorPresentation(for: errorKey)
                    HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                        Text(loc[error.textKey])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.danger)
                        Spacer(minLength: 0)
                        if error.canRetry {
                            DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small) {
                                Task { await viewModel.load() }
                            }
                        }
                    }
                }

                if isOffline {
                    Text(loc[.recently_deleted_offline_explanation])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.textTertiary)
                }

                if viewModel.isLoading && viewModel.rows.isEmpty {
                    SkeletonList()
                } else if viewModel.hasLoaded && viewModel.rows.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text(loc[.recently_deleted_empty_title])
                        } icon: {
                            MaterialSymbol(.delete, size: 44)
                        }
                    } description: {
                        Text(loc[.recently_deleted_empty_body])
                    }
                } else if !viewModel.rows.isEmpty {
                    intro
                    ForEach(viewModel.rows) { row in
                        pageRow(row)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.top, DocsSpacing.space3xs)
            .padding(.bottom, DocsSpacing.spaceMD)
            .chromeColumn()
            .frame(maxWidth: .infinity)
        }
        .refreshable {
            // Unstructured on purpose, as every list here: SwiftUI may cancel the refresh
            // action's task while the rows update under it.
            await Task { await viewModel.load() }.value
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.surfacePage)
        .navigationTitle(loc[.profile_recently_deleted])
        .navigationBarTitleDisplayMode(.inline)
        .task(id: LoadKey(signInGeneration: signInGeneration, isOffline: isOffline)) { await viewModel.load() }
        .onChange(of: signInGeneration) { viewModel.signInChanged() }
        .onChange(of: viewModel.restoredDocument) { _, document in
            guard let document else { return }
            // A toast, not an alert: the page is back, and this only offers to go there.
            toastMessage = ToastMessage(
                loc.format(.recently_deleted_restored, loc.documentTitle(document.title)),
                actionLabel: loc[.recently_deleted_open],
                action: { onOpenDocument(document) })
        }
        .alert(
            loc[.recently_deleted_parent_deleted_title],
            isPresented: Binding(
                get: { viewModel.parentStillDeletedID != nil },
                set: { if !$0 { viewModel.parentStillDeletedID = nil } })
        ) {
            Button(loc[.common_close]) {}
        } message: {
            Text(loc[.recently_deleted_parent_deleted_message])
        }
        .toast($toastMessage)
    }

    /// What the list is, and the server's own number. Read from `config/`, so a deployment that
    /// keeps pages for a week says so.
    private var intro: some View {
        Text(
            loc.plural(
                viewModel.cutoffDays, one: .recently_deleted_intro_one, other: .recently_deleted_intro_other)
        )
        .font(DocsFont.footnote)
        .foregroundStyle(theme.colors.textTertiary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func pageRow(_ row: RecentlyDeletedRow) -> some View {
        let title = loc.documentTitle(row.title)
        return HStack(spacing: DocsSpacing.spaceSM) {
            VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                Text(title)
                    .font(DocsFont.body)
                    .foregroundStyle(theme.colors.textPrimary)
                Text(
                    recentlyDeletedSubtitle(
                        deletedAt: row.deletedAt, now: Date(), cutoffDays: viewModel.cutoffDays,
                        loc: loc)
                )
                .font(DocsFont.footnote)
                .foregroundStyle(theme.colors.textTertiary)
            }
            Spacer(minLength: 0)
            if viewModel.restoringID == row.id {
                ProgressView()
                    .accessibilityLabel(loc.format(.recently_deleted_restore_a11y, title))
            } else {
                DocsButton(
                    title: loc[.recently_deleted_restore], variant: .secondary, color: .brand, size: .small,
                    pill: true,
                    action: { Task { await viewModel.restore(row) } }
                )
                .accessibilityLabel(loc.format(.recently_deleted_restore_a11y, title))
                // A 44 pt target whatever the pill's own height works out to.
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .disabled(isOffline || viewModel.restoringID != nil)
            }
        }
        .padding(.vertical, DocsSpacing.space2xs)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .accessibilityElement(children: .contain)
    }
}

#Preview {
    NavigationStack {
        RecentlyDeletedScreen(
            viewModel: RecentlyDeletedViewModel(
                client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!))
        )
    }
    .environment(LocalizationStore())
}
