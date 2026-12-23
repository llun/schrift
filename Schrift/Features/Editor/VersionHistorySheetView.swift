import SwiftUI

/// The day and time that tell two versions apart, and that find the same one on the web.
func versionRowTitle(_ version: DocumentVersion, locale: Locale) -> String {
    version.lastModified.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
}

/// Localized "last modified" caption for a version row, mirroring
/// `documentRowDate` (`Home/MainTabView.swift`).
func versionRowDate(_ version: DocumentVersion, locale: Locale) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    formatter.locale = locale
    return formatter.localizedString(for: version.lastModified, relativeTo: Date())
}

/// Read-only version history (Phase F, tasks F1-F3). There is no in-app
/// restore: the versions retrieve/restore API can't be verified end-to-end in
/// this headless environment, and restoring would touch the safety-critical
/// full-overwrite save path (see `docs/standards/editor-save.md`), so it is deferred
/// to F4. Older rows are display-only; "Restore on the web" is the one
/// restore affordance, and it hands off to the web app instead.
struct VersionHistorySheetView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: VersionHistoryViewModel
    var restoreURL: URL?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(LocalizationStore.self) private var loc
    /// Reference height of the scrolling version list at the default text size;
    /// scaled so the list keeps showing a comparable number of versions rather
    /// than shrinking to one row at larger sizes.
    @ScaledMetric(relativeTo: .body) private var listMaxHeight: CGFloat = 340

    var body: some View {
        // A flat, boxless sheet (handoff `Sheet`): a pinned `SheetHeader` over the
        // version list drawn directly on the page surface — no `ListSection` card
        // and no inter-row divider, matching the Options sheet. The version list
        // is the only scrolling region; the "Restore on the web" row is pinned
        // below it so it stays reachable.
        VStack(spacing: 0) {
            SheetHeader(title: loc[.versions_title], closeLabel: loc[.common_close], onClose: { dismiss() })

            if viewModel.availability.isOffline {
                Text(loc[.versions_offline_explanation])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.textSecondary)
                    .padding(.horizontal, DocsSpacing.gutter)
            } else if viewModel.isHistoryOnWebOnly {
                Text(loc[.versions_web_only])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.bottom, DocsSpacing.spaceXS)
            } else if let errorKey = viewModel.errorKey {
                HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                    Text(loc[errorKey])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                        .announcedToVoiceOver(loc[errorKey])
                    Spacer(minLength: 0)
                    // The same load, since nothing else on this sheet repeats it.
                    DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small) {
                        Task { await viewModel.load() }
                    }
                }
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.bottom, DocsSpacing.spaceXS)
            }

            ScrollView {
                Group {
                    if viewModel.isLoading {
                        SkeletonList()
                    } else if viewModel.versions.isEmpty {
                        if viewModel.errorKey == nil, !viewModel.isHistoryOnWebOnly,
                            !viewModel.availability.isOffline
                        {
                            Text(loc[.versions_empty])
                                .font(DocsFont.footnote)
                                .foregroundStyle(theme.colors.textTertiary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, DocsSpacing.spaceLG)
                        }
                    } else {
                        VStack(spacing: 0) {
                            ForEach(viewModel.versions) { version in
                                versionRow(version)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: listMaxHeight)

            if let restoreURL, !viewModel.availability.isOffline {
                // Sits directly below the scrolling list, not pinned to the sheet
                // bottom (the filled VStack leaves page surface below it at the
                // `.large` detent). The bottom padding keeps it off the home
                // indicator when content fills the detent.
                ListRow(
                    icon: .open_in_new,
                    title: loc[.versions_restore_web],
                    action: { openURL(restoreURL) }
                )
                .padding(.bottom, DocsSpacing.spaceSM)
            }
        }
        // Fill the sheet so the flat page surface reaches the edges at the
        // `.large` detent, rather than the content-sized VStack leaving the
        // system sheet background showing below the capped list.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(theme.colors.surfacePage)
        .presentationBackground(theme.colors.surfacePage)
        .task(id: viewModel.availability.token) {
            await viewModel.load()
        }
    }

    private func versionRow(_ version: DocumentVersion) -> some View {
        HStack(spacing: DocsSpacing.spaceSM) {
            MaterialSymbol(.schedule, size: 20)
                .foregroundStyle(theme.colors.textSecondary)
                .frame(width: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(versionRowTitle(version, locale: loc.locale))
                    .font(DocsFont.body)
                    .foregroundStyle(theme.colors.textPrimary)
                Text(versionRowDate(version, locale: loc.locale))
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.textTertiary)
            }

            Spacer()

            if version.isCurrent {
                Text(loc[.versions_current])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.success)
            }
        }
        .padding(.horizontal, DocsSpacing.gutter)
        .padding(.vertical, DocsSpacing.spaceSM - DocsSpacing.space4xs)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        // One stop, not three: the timestamp, its relative date and the "Current" marker are one
        // fact about one version, and the newest keeps its state as the selected trait.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenVersionLabel(version))
        .accessibilityAddTraits(version.isCurrent ? [.isButton, .isSelected] : .isButton)
    }

    /// What one version is, in one sentence: when it was saved, how long ago, and whether it is
    /// the current one — the three Texts the row draws.
    private func spokenVersionLabel(_ version: DocumentVersion) -> String {
        var parts = [versionRowTitle(version, locale: loc.locale), versionRowDate(version, locale: loc.locale)]
        if version.isCurrent { parts.append(loc[.versions_current]) }
        return parts.joined(separator: ", ")
    }
}

#Preview {
    VersionHistorySheetView(
        viewModel: VersionHistoryViewModel(
            client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!),
            documentID: UUID()
        ),
        restoreURL: URL(string: "https://docs.llun.dev/docs/abc/")
    )
    .environment(LocalizationStore())
}
