import SchriftCore
import SwiftUI

/// The one row for downloading every page: it starts, stops, continues and updates the download,
/// and says how far it is.
struct OfflineDownloadRow: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    @Bindable var downloader: OfflineDownloader
    let isOffline: Bool

    var body: some View {
        let status = downloader.status
        let isRunning = status.isRunning
        let isDisabled = isOffline && !isRunning
        VStack(spacing: 0) {
            ListRow(
                icon: status.isDownloaded ? .cloud_done : .download,
                title: loc[status.titleKey],
                subtitle: offlineDownloadSubtitle(status, loc: loc),
                value: status.actionKey.map { loc[$0] },
                action: {
                    if isRunning { downloader.stop() } else { Task { await downloader.start() } }
                }
            )
            .disabled(isDisabled)
            .opacity(isDisabled ? 0.4 : 1)
            .accessibilityIdentifier("profile.offlineDownload")
            if case .downloading(let done, let total) = status {
                ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                    .tint(theme.colors.brandFill)
                    .padding(.bottom, DocsSpacing.space2xs)
                    // The row above already says how far it is.
                    .accessibilityHidden(true)
            }
        }
        .alert(loc[.offline_mobile_title], isPresented: $downloader.asksAboutCostlyNetwork) {
            Button(loc[.common_cancel], role: .cancel) {}
            Button(loc[.offline_mobile_confirm]) { downloader.startOnCostlyNetwork() }
        } message: {
            Text(loc[.offline_mobile_message])
        }
    }
}

extension OfflineDownloader.Status {
    fileprivate var isRunning: Bool {
        switch self {
        case .finding, .downloading: true
        case .never, .paused, .downloaded: false
        }
    }

    fileprivate var isDownloaded: Bool {
        if case .downloaded = self { true } else { false }
    }

    fileprivate var titleKey: L10nKey {
        switch self {
        case .never: .offline_download
        case .finding, .downloading: .offline_downloading
        case .paused: .offline_paused
        case .downloaded: .offline_downloaded
        }
    }

    /// nil for the first download: the title says what the row does.
    fileprivate var actionKey: L10nKey? {
        switch self {
        case .never: nil
        case .finding, .downloading: .offline_stop
        case .paused: .offline_continue
        case .downloaded: .offline_update
        }
    }
}

@MainActor
func offlineDownloadSubtitle(_ status: OfflineDownloader.Status, loc: LocalizationStore) -> String? {
    switch status {
    case .never:
        return loc[.offline_download_hint]
    case .finding:
        return loc[.offline_finding]
    case .downloading(let done, let total):
        return loc.format(.outline_match_position, done, total)
    case .paused(let done, let total):
        return total > 0 ? loc.format(.outline_match_position, done, total) : nil
    case .downloaded(let pages, let missing, let date):
        let formatter = DateFormatter()
        formatter.locale = loc.locale
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        let count =
            missing > 0
            ? loc.format(.outline_match_position, pages - missing, pages)
            : loc.plural(pages, one: .docrow_pages_one, other: .docrow_pages_other)
        return "\(count) · \(formatter.string(from: date))"
    }
}
