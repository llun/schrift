import SwiftUI

/// The versions of one day, newest first.
struct VersionDay: Equatable, Identifiable {
    let day: Date
    let versions: [PageVersion]
    var id: Date { day }
}

func versionDays(_ versions: [PageVersion], calendar: Calendar = .current) -> [VersionDay] {
    Dictionary(grouping: versions) { calendar.startOfDay(for: $0.date) }
        .map { VersionDay(day: $0.key, versions: $0.value) }
        .sorted { $0.day > $1.day }
}

/// "Today", "Yesterday", "December 2", or with the year when it is not this one.
func versionDayTitle(_ day: Date, locale: Locale, calendar: Calendar = .current, now: Date = Date()) -> String {
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
        calendar.isDate(day, inSameDayAs: now) || calendar.isDate(day, inSameDayAs: yesterday)
    {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.dateTimeStyle = .named
        formatter.formattingContext = .beginningOfSentence
        return formatter.localizedString(from: DateComponents(day: calendar.isDate(day, inSameDayAs: now) ? 0 : -1))
    }
    var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).month(.wide).day()
    if !calendar.isDate(day, equalTo: now, toGranularity: .year) { style = style.year() }
    return day.formatted(style)
}

func versionTime(_ version: PageVersion, locale: Locale, calendar: Calendar = .current) -> String {
    version.date.formatted(
        Date.FormatStyle(
            date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
}

/// A page's earlier versions by day. A tap opens one as a clean copy, which can be restored.
struct VersionHistorySheetView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: VersionHistoryViewModel
    /// The page's title now: a title is not part of its history.
    var title = ""
    var serverOrigin = ""
    /// Whether this account may change the page.
    var canRestore = false
    var onRestored: (@escaping UndoRestore) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        // A flat, boxless sheet (handoff `Sheet`): a pinned `SheetHeader` over the versions,
        // drawn directly on the page surface.
        VStack(spacing: 0) {
            SheetHeader(title: loc[.versions_title], closeLabel: loc[.common_close], onClose: { dismiss() })

            if viewModel.availability.isOffline {
                Text(loc[.versions_offline_explanation])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.textSecondary)
                    .padding(.horizontal, DocsSpacing.gutter)
            } else if let errorKey = viewModel.errorKey {
                HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                    Text(loc[errorKey])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                        .announcedToVoiceOver(loc[errorKey], repeatInterval: 1)
                    Spacer(minLength: 0)
                    if viewModel.versions.isEmpty {
                        // The same load, since nothing else on this sheet repeats it.
                        DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small) {
                            Task { await viewModel.load() }
                        }
                    }
                }
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.bottom, DocsSpacing.spaceXS)
            }

            ScrollView {
                if viewModel.isLoading, viewModel.versions.isEmpty {
                    SkeletonList()
                } else if viewModel.versions.isEmpty {
                    if viewModel.errorKey == nil, !viewModel.availability.isOffline {
                        Text(loc[.versions_empty])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.textTertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, DocsSpacing.spaceLG)
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(versionDays(viewModel.versions)) { day in
                            dayHeader(versionDayTitle(day.day, locale: loc.locale))
                            ForEach(day.versions) { row($0) }
                        }
                    }
                    .padding(.bottom, DocsSpacing.spaceBase)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(theme.colors.surfacePage)
        .presentationBackground(theme.colors.surfacePage)
        .task(id: viewModel.availability.token) {
            await viewModel.load()
        }
        .fullScreenCover(item: $viewModel.opened) { opened in
            VersionPreviewScreen(
                viewModel: viewModel, opened: opened, title: title, serverOrigin: serverOrigin,
                canRestore: canRestore, onRestored: onRestored
            )
            .environment(loc)
        }
    }

    private func dayHeader(_ title: String) -> some View {
        Text(title.uppercased(with: loc.locale))
            .font(DocsFont.footnote.weight(.semibold))
            .docsTracking(DocsTypographySpec.footnote, DocsTracking.eyebrow)
            .foregroundStyle(theme.colors.textTertiary)
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.top, DocsSpacing.spaceSM)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func row(_ version: PageVersion) -> some View {
        let time = versionTime(version, locale: loc.locale)
        let authors = versionAuthors(version, viewModel: viewModel, loc: loc)
        if version.id == viewModel.versions.first?.id {
            let stacked = rowUsesStackedLayout(dynamicTypeSize)
            let layout =
                stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(spacing: DocsSpacing.spaceSM))
            layout {
                ListRow(icon: .history, title: time, subtitle: authors)
                Text(loc[.versions_current])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.success)
                    .padding(stacked ? .horizontal : .trailing, DocsSpacing.gutter)
            }
            .accessibilityElement(children: .combine)
        } else {
            ListRow(icon: .history, title: time, subtitle: authors, showsChevron: true) {
                Task { await viewModel.open(version) }
            }
            .opacity(viewModel.openingID == version.id ? 0.5 : 1)
            .disabled(viewModel.openingID != nil || viewModel.availability.isOffline)
        }
    }
}

@MainActor
private func versionAuthors(
    _ version: PageVersion, viewModel: VersionHistoryViewModel, loc: LocalizationStore
) -> String? {
    viewModel.authors(
        of: version, you: loc[.versions_author_you], someoneElse: loc[.versions_author_other], locale: loc.locale)
}

/// An old version of the page, to read, with Restore at the top.
private struct VersionPreviewScreen: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(LocalizationStore.self) private var loc
    let viewModel: VersionHistoryViewModel
    let opened: VersionHistoryViewModel.OpenedVersion
    let title: String
    let serverOrigin: String
    let canRestore: Bool
    let onRestored: (@escaping UndoRestore) -> Void
    @State private var isConfirming = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if let errorKey = viewModel.restoreErrorKey {
                Text(loc[errorKey])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.danger)
                    .announcedToVoiceOver(loc[errorKey], repeatInterval: 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.bottom, DocsSpacing.spaceXS)
            }
            NativeEditorView(
                session: opened.session, title: title, serverOrigin: serverOrigin, showsStandaloneChrome: false,
                headerContent: {
                    AnyView(
                        Text(title)
                            .documentFont(DocsTypographySpec.title1)
                            .docsTracking(DocsTypographySpec.title1, DocsTracking.tight)
                            .foregroundStyle(theme.colors.textPrimary)
                            .accessibilityAddTraits(.isHeader)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, EditorBlockMetrics.gutter)
                            .padding(.vertical, DocsSpacing.spaceSM))
                },
                outlineShortcutEnabled: false, externalIsEditing: false)
        }
        .background(theme.colors.surfacePage)
        .alert(loc[.versions_restore_confirm_title], isPresented: $isConfirming) {
            Button(loc[.common_cancel], role: .cancel) {}
            Button(loc[.recently_deleted_restore]) {
                Task { if let undo = await viewModel.restore(opened.version) { onRestored(undo) } }
            }
        } message: {
            Text(loc[.versions_restore_confirm_message])
        }
    }

    private var header: some View {
        VStack(spacing: DocsSpacing.spaceXS) {
            HStack(spacing: DocsSpacing.spaceSM) {
                IconButton(icon: .arrow_back_ios_new, label: loc[.history_back], variant: .outline) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(viewModel.isRestoring)
                if rowUsesStackedLayout(dynamicTypeSize) { Spacer(minLength: 0) } else { heading }
                if canRestore {
                    DocsButton(
                        title: loc[.recently_deleted_restore], pill: true,
                        isDisabled: viewModel.isRestoring || viewModel.availability.isOffline
                    ) { isConfirming = true }
                    .accessibilityIdentifier("versions.restore")
                }
            }
            if rowUsesStackedLayout(dynamicTypeSize) { heading }
        }
        .padding(.horizontal, DocsSpacing.gutter)
        .padding(.vertical, DocsSpacing.spaceXS)
    }

    private var heading: some View {
        VStack(spacing: 0) {
            Text(when)
                .font(DocsFont.body.weight(.semibold))
                .foregroundStyle(theme.colors.textPrimary)
            if let authors = versionAuthors(opened.version, viewModel: viewModel, loc: loc) {
                Text(authors)
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.textSecondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var when: String {
        let version = opened.version
        return "\(versionDayTitle(version.date, locale: loc.locale)), \(versionTime(version, locale: loc.locale))"
    }
}

#Preview {
    VersionHistorySheetView(
        viewModel: VersionHistoryViewModel(
            client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!),
            documentID: UUID()
        )
    )
    .environment(LocalizationStore())
}
