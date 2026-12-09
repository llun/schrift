import SchriftCore
import SwiftUI

/// One document's text on the watch: the title, the cached Markdown's blocks, and
/// a footer saying when the iPhone last sent it. A document with no cached text
/// shows the not-synced state instead. The document is looked up in the current
/// snapshot on every render, so a newer snapshot updates an open reader.
struct WatchReaderView: View {
    let documentID: UUID
    let store: WatchSnapshotStore
    let localization: LocalizationStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(WatchPalette.title)
                if let markdown = document?.markdown {
                    let lines = watchReaderLines(parseEditorBlocks(markdown), labels: labels)
                    ForEach(lines.indices, id: \.self) { index in
                        lineView(lines[index])
                    }
                    Text(syncedText)
                        .font(.caption2)
                        .foregroundStyle(WatchPalette.age)
                        .padding(.top, 4)
                } else {
                    notSynced
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
        }
        .background(WatchPalette.canvas)
    }

    private var document: WatchDocument? {
        guard let snapshot = store.snapshot else { return nil }
        return (snapshot.pinned + snapshot.recent).first { $0.id == documentID }
    }

    private var title: String {
        let raw = document?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? localization[.common_untitled] : raw
    }

    private var labels: WatchReaderLabels {
        WatchReaderLabels(
            image: localization[.editor_image_a11y],
            attachment: localization[.watch_reader_attachment],
            checked: localization[.editor_checklist_state_done_a11y],
            unchecked: localization[.editor_checklist_state_not_done_a11y])
    }

    private var syncedText: String {
        guard let syncedAt = store.snapshot?.syncedAt else { return "" }
        return watchReaderSyncedText(
            syncedAt: syncedAt, now: Date(), locale: localization.locale,
            format: localization[.watch_reader_synced])
    }

    private var notSynced: some View {
        VStack(spacing: 6) {
            WatchGlyph(codepoint: WatchGlyph.cloudOff, size: 28)
                .foregroundStyle(WatchPalette.age)
            Text(localization[.watch_reader_not_synced])
                .font(.footnote)
                .foregroundStyle(WatchPalette.age)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    @ViewBuilder
    private func lineView(_ line: WatchReaderLine) -> some View {
        Group {
            switch line.kind {
            case .heading(let level):
                Text(inline(line.text))
                    .font(headingFont(level))
                    .foregroundStyle(WatchPalette.title)
                    .accessibilityAddTraits(.isHeader)
            case .paragraph:
                Text(inline(line.text))
                    .font(.body)
                    .foregroundStyle(WatchPalette.title)
            case .bullet, .numbered:
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(line.prefix ?? "")
                        .font(.body)
                        .foregroundStyle(WatchPalette.title)
                    Text(inline(line.text))
                        .font(.body)
                        .foregroundStyle(WatchPalette.title)
                }
            case .checklist(let checked):
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    WatchGlyph(
                        codepoint: checked ? WatchGlyph.checkBox : WatchGlyph.checkBoxOutlineBlank,
                        size: 18, scales: true
                    )
                    .foregroundStyle(checked ? WatchPalette.glyph : WatchPalette.age)
                    Text(inline(line.text))
                        .font(.body)
                        .foregroundStyle(WatchPalette.title)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line.accessibilityLabel)
            case .quote:
                HStack(alignment: .top, spacing: 6) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(WatchPalette.glyph)
                        .frame(width: 2)
                    Text(inline(line.text))
                        .font(.body)
                        .foregroundStyle(WatchPalette.age)
                }
            case .code:
                Text(line.text)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(WatchPalette.title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(WatchPalette.platter))
            case .divider:
                Rectangle()
                    .fill(WatchPalette.age.opacity(0.4))
                    .frame(height: 1)
            case .media:
                Text(line.text)
                    .font(.footnote)
                    .foregroundStyle(WatchPalette.age)
            case .unknown:
                Text(line.text)
                    .font(.body)
                    .foregroundStyle(WatchPalette.title)
            }
        }
        .padding(.leading, CGFloat(line.indent) * 8)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.weight(.bold)
        case 2: return .headline
        default: return .subheadline.weight(.bold)
        }
    }

    /// Inline markdown (bold, italic, code, links) with its syntax hidden; plain
    /// text when the parser rejects it.
    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
