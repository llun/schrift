import SchriftCore
import SwiftUI

@main
struct SchriftWatchApp: App {
    @State private var localization = LocalizationStore()
    @State private var store = WatchSnapshotStore()

    var body: some Scene {
        WindowGroup {
            WatchRootView(store: store, localization: localization)
        }
    }
}

/// The watch's whole screen for now: the empty state until the iPhone sends a
/// snapshot, then a plain list of titles in Pinned and Recent. The real list
/// design comes in a later PR.
private struct WatchRootView: View {
    let store: WatchSnapshotStore
    let localization: LocalizationStore

    var body: some View {
        if let snapshot = store.snapshot, !snapshot.pinned.isEmpty || !snapshot.recent.isEmpty {
            List {
                if !snapshot.pinned.isEmpty {
                    Section(localization[.home_section_pinned]) {
                        rows(snapshot.pinned)
                    }
                }
                if !snapshot.recent.isEmpty {
                    Section(localization[.home_section_recent]) {
                        rows(snapshot.recent)
                    }
                }
            }
        } else {
            ContentUnavailableView {
                Label(localization[.home_empty_title], systemImage: "doc.text")
            } description: {
                Text(localization[.watch_empty_body])
            }
        }
    }

    private func rows(_ documents: [WatchDocument]) -> some View {
        ForEach(documents) { document in
            Text(document.title ?? localization[.common_untitled])
        }
    }
}
