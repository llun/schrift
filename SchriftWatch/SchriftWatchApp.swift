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
/// long ago it changed. A row opens that document's reader.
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
                .navigationDestination(for: UUID.self) { id in
                    WatchReaderView(documentID: id, store: store, localization: localization)
                }
            } else {
                ContentUnavailableView {
                    Label {
                        Text(localization[.home_empty_title])
                    } icon: {
                        WatchGlyph(codepoint: WatchGlyph.description, size: 32)
                    }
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
            NavigationLink(value: document.id) {
                WatchDocumentRow(
                    text: watchRowText(
                        for: document, now: now, locale: localization.locale,
                        untitled: localization[.common_untitled])
                )
            }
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
                WatchGlyph(codepoint: WatchGlyph.description, size: 18)
                    .foregroundStyle(WatchPalette.glyph)
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }
}

/// The Sketch watch boards' palette, always dark (watchOS has no light appearance). The
/// watch target cannot link the app's DesignSystem, so the values are copied here by name:
/// canvas black, tile `DocsColorHexDark.brandFillSoft`, glyph the boards' brand-400 accent
/// (`DocsColorHex.borderFocus`), title white, age `DocsColorHexDark.textTertiary`.
enum WatchPalette {
    static let canvas = Color.black
    static let tileFill = Color(hex: 0x2C2C50)
    /// The platter of a code block and of a table row's card: `DocsColorHexDark.surfaceMuted`.
    static let platter = Color(hex: 0x2A2A34)
    static let glyph = Color(hex: 0x8184FC)
    static let title = Color.white
    static let age = Color(hex: 0x9494AA)
}

/// A Material Symbols glyph from the app's bundled icon font (the design system's one icon
/// set, never SF Symbols). The watch's few codepoints are named here; they match
/// `MaterialIcon` in the app. Fixed size by default (a hard-bounded tile); `scales`
/// grows it with Dynamic Type for a glyph that sits beside text.
struct WatchGlyph: View {
    static let description: UInt32 = 0xE873
    static let checkBox: UInt32 = 0xE9DE
    static let checkBoxOutlineBlank: UInt32 = 0xE835
    static let cloudOff: UInt32 = 0xE2C1
    /// Material Symbols `schedule`: a tick waiting for the iPhone.
    static let schedule: UInt32 = 0xEFD6

    let codepoint: UInt32
    let size: CGFloat
    var scales = false

    var body: some View {
        Text(String(Character(Unicode.Scalar(codepoint)!)))
            .font(
                scales
                    ? .custom("MaterialSymbolsOutlined-Regular", size: size, relativeTo: .body)
                    : .custom("MaterialSymbolsOutlined-Regular", fixedSize: size)
            )
            .accessibilityHidden(true)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}
