import SwiftUI

/// The end row of a paged list (Home's Recent and inline results, Shared, Search): two placeholder
/// rows while a next page exists, which load it once scrolled into view, or "Couldn't load more"
/// with Try again after a failure. Nothing past the last page or offline (`LoadMoreState.hidden`).
///
/// The lists are plain `VStack`s, so `onAppear` would fire at first layout for every page; the
/// trigger is scroll visibility instead, and it only fires on the edge into `.idle && visible`, so
/// a page that lands with the end still on screen (a tall iPad) asks for one more, never all at once.
struct LoadMoreFooter: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    let state: LoadMoreState
    var shape: SkeletonRow.Shape = .ledger
    var onLoadMore: () -> Void

    @State private var isVisible = false

    var body: some View {
        Group {
            switch state {
            case .hidden:
                EmptyView()
            case .idle, .loading:
                // One branch for both, so the rows keep their identity (and shimmer) across the request.
                SkeletonList(rows: 2, shape: shape)
                    .onScrollVisibilityChange(threshold: 0.1) { isVisible = $0 }
                    // Removed rows report nothing, so a stale `true` would load the moment they return.
                    .onDisappear { isVisible = false }
            case .failed:
                HStack(alignment: .center, spacing: DocsSpacing.spaceXS) {
                    Text(loc[.common_load_more_failed])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                    Spacer(minLength: 0)
                    DocsButton(
                        title: loc[.common_try_again], variant: .secondary, size: .small, action: onLoadMore)
                }
                .padding(.horizontal, DocsSpacing.spaceXS)
                .padding(.vertical, DocsSpacing.spaceXS)
                .announcedToVoiceOver(loc[.common_load_more_failed], repeatInterval: 1)
            }
        }
        .onChange(of: state == .idle && isVisible) { _, shouldLoad in
            if shouldLoad { onLoadMore() }
        }
    }
}

#Preview {
    VStack(spacing: DocsSpacing.spaceBase) {
        LoadMoreFooter(state: .loading, onLoadMore: {})
        LoadMoreFooter(state: .loading, shape: .shared, onLoadMore: {})
        LoadMoreFooter(state: .failed, onLoadMore: {})
    }
    .padding()
    .environment(LocalizationStore())
}
