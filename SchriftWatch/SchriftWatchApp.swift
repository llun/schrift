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

/// The watch's document list: Pinned then Recent, each row a tile, the title and how
/// long ago it changed. Rows do not open anything yet; the reader is the next change.
private struct WatchRootView: View {
    let store: WatchSnapshotStore
    let localization: LocalizationStore

    var body: some View {
        NavigationStack {
            if let snapshot = store.snapshot, !snapshot.pinned.isEmpty || !snapshot.recent.isEmpty {
                let now = Date()
                List {
                    if !snapshot.pinned.isEmpty {
                        Section {
                            rows(snapshot.pinned, now: now)
                        } header: {
                            sectionHeader(.home_section_pinned)
                        }
                    }
                    if !snapshot.recent.isEmpty {
                        Section {
                            rows(snapshot.recent, now: now)
                        } header: {
                            sectionHeader(.home_section_recent)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(WatchPalette.canvas)
            } else {
                ContentUnavailableView {
                    Label(localization[.home_empty_title], systemImage: "doc.text")
                } description: {
                    Text(localization[.watch_empty_body])
                }
                .background(WatchPalette.canvas)
            }
        }
    }

    private func sectionHeader(_ key: L10nKey) -> some View {
        Text(localization[key])
            .font(.footnote.weight(.semibold))
            .foregroundStyle(WatchPalette.age)
            .textCase(nil)
    }

    private func rows(_ documents: [WatchDocument], now: Date) -> some View {
        ForEach(documents) { document in
            WatchDocumentRow(
                text: watchRowText(
                    for: document, now: now, locale: localization.locale,
                    untitled: localization[.common_untitled])
            )
            .listRowBackground(Color.clear)
        }
    }
}

/// One document: a soft tile holding the title's emoji (or a page glyph), the title on up
/// to two lines, and the relative update time under it.
private struct WatchDocumentRow: View {
    let text: (emoji: String?, title: String, age: String?)

    var body: some View {
        HStack(spacing: 8) {
            tile
            VStack(alignment: .leading, spacing: 1) {
                Text(text.title)
                    .font(.body)
                    .foregroundStyle(WatchPalette.title)
                    .lineLimit(2)
                if let age = text.age {
                    Text(age)
                        .font(.caption2)
                        .foregroundStyle(WatchPalette.age)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var tile: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(WatchPalette.tileFill)
            if let emoji = text.emoji {
                Text(emoji)
                    .font(.system(size: 16))
            } else {
                Image(systemName: "doc.text")
                    .font(.system(size: 15))
                    .foregroundStyle(WatchPalette.glyph)
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }
}

/// The watch board's dark palette: the app's dark-theme brand fill and text tokens.
private enum WatchPalette {
    static let canvas = Color.black
    static let tileFill = Color(hex: 0x2C2C50)
    static let glyph = Color(hex: 0x8184FC)
    static let title = Color.white
    static let age = Color(hex: 0x9494AA)
}

extension Color {
    fileprivate init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}
