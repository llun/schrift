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
    @State private var parseCache = WatchReaderParseCache()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(WatchPalette.title)
                if let markdown = document?.markdown {
                    let parsed = parseCache.document(
                        markdown: markdown, language: localization.language, labels: labels)
                    ForEach(parsed.lines.indices, id: \.self) { index in
                        lineView(parsed.lines[index], itemCount: parsed.checklistItemCount)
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
            unchecked: localization[.editor_checklist_state_not_done_a11y],
            pending: localization[.watch_reader_pending],
            readOnly: localization[.watch_reader_read_only])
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

    private func pendingTick(ordinal: Int, text: String) -> WatchTick? {
        store.pendingTicks.first {
            $0.documentID == documentID && $0.ordinal == ordinal && $0.text == text
        }
    }

    @ViewBuilder
    private func lineView(_ parsed: WatchParsedLine, itemCount: Int) -> some View {
        let line = parsed.line
        Group {
            switch line.kind {
            case .heading(let level):
                Text(parsed.attributedText)
                    .font(headingFont(level))
                    .foregroundStyle(WatchPalette.title)
                    .accessibilityAddTraits(.isHeader)
            case .paragraph:
                Text(parsed.attributedText)
                    .font(.body)
                    .foregroundStyle(WatchPalette.title)
            case .bullet, .numbered:
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(line.prefix ?? "")
                        .font(.body)
                        .foregroundStyle(WatchPalette.title)
                    Text(parsed.attributedText)
                        .font(.body)
                        .foregroundStyle(WatchPalette.title)
                }
            case .checklist(let checked):
                checklistLine(parsed, checked: checked, itemCount: itemCount)
            case .quote:
                HStack(alignment: .top, spacing: 6) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(WatchPalette.glyph)
                        .frame(width: 2)
                    Text(parsed.attributedText)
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
            case .tableRow(let fields):
                tableCard(title: parsed.attributedText, fields: fields)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(line.accessibilityLabel)
            case .unknown:
                Text(line.text)
                    .font(.body)
                    .foregroundStyle(WatchPalette.title)
            }
        }
        .padding(.leading, CGFloat(line.indent) * 8)
    }

    /// One table row as a card: the first cell as its title, then each other cell
    /// beside its column's name, or under it when the two do not fit on one line.
    private func tableCard(title: AttributedString, fields: [WatchTableField]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if !title.characters.isEmpty {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(WatchPalette.title)
            }
            ForEach(fields.indices, id: \.self) { index in
                if let label = fields[index].label {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            fieldLabel(label)
                            Spacer(minLength: 0)
                            fieldValue(fields[index].value)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            fieldLabel(label)
                            fieldValue(fields[index].value)
                        }
                    }
                } else {
                    fieldValue(fields[index].value)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(WatchPalette.platter))
    }

    private func fieldLabel(_ text: AttributedString) -> some View {
        Text(text).font(.footnote).foregroundStyle(WatchPalette.age)
    }

    private func fieldValue(_ text: AttributedString) -> some View {
        Text(text).font(.footnote).foregroundStyle(WatchPalette.title)
    }

    /// A checklist line: tappable across the whole row when the iPhone holds a
    /// replica it can write, so a tap flips the shown state at once and queues the
    /// tick; a pending tick shows a small schedule glyph and says so to VoiceOver.
    /// A row that cannot be ticked draws a quieter box, is not a button, and tells
    /// VoiceOver it is read-only. A done item is struck through.
    @ViewBuilder
    private func checklistLine(_ parsed: WatchParsedLine, checked: Bool, itemCount: Int) -> some View {
        let text = parsed.spokenText
        let ordinal = parsed.checklistOrdinal
        let tickTarget: (ordinal: Int, owner: UUID)? =
            document?.canTick == true
            ? ordinal.flatMap { ord in store.snapshot?.ownerUserID.map { (ord, $0) } }
            : nil
        let pending = tickTarget.flatMap { pendingTick(ordinal: $0.ordinal, text: text) }
        let shown = pending?.checked ?? checked
        let presentation = watchChecklistPresentation(
            text: text, checked: shown, canTick: tickTarget != nil, isPending: pending != nil, labels: labels)
        let row = HStack(alignment: .firstTextBaseline, spacing: 4) {
            WatchGlyph(
                codepoint: shown ? WatchGlyph.checkBox : WatchGlyph.checkBoxOutlineBlank,
                size: 18, scales: true
            )
            .foregroundStyle(checkboxColor(for: presentation.checkboxStyle))
            Text(parsed.attributedText)
                .font(.body)
                .foregroundStyle(WatchPalette.title)
                .strikethrough(shown)
            if pending != nil {
                WatchGlyph(codepoint: WatchGlyph.schedule, size: 12, scales: true)
                    .foregroundStyle(WatchPalette.age)
            }
        }
        // The whole row is the target, not just the box and the words.
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .contentShape(Rectangle())
        if let tickTarget {
            WatchChecklistRow(
                action: {
                    store.addTick(
                        WatchTick(
                            id: UUID(), documentID: documentID, ownerUserID: tickTarget.owner,
                            ordinal: tickTarget.ordinal, text: text, itemCount: itemCount, checked: !shown,
                            madeAt: Date()))
                },
                content: { row }
            )
            .accessibilityLabel(presentation.accessibilityLabel)
        } else {
            row
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(presentation.accessibilityLabel)
        }
    }

    private func checkboxColor(for style: WatchChecklistPresentation.CheckboxStyle) -> Color {
        switch style {
        case .interactiveChecked: WatchPalette.glyph
        case .interactiveUnchecked, .readOnlyChecked: WatchPalette.age
        case .readOnlyUnchecked: WatchPalette.age.opacity(0.6)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.weight(.bold)
        case 2: return .headline
        default: return .subheadline.weight(.bold)
        }
    }
}

/// One tappable checklist row. The selection haptic triggers on this row's own
/// taps, never on what the row shows: a newer snapshot from the iPhone flips a
/// tick without one.
private struct WatchChecklistRow<Content: View>: View {
    let action: () -> Void
    let content: Content
    @State private var taps = 0

    init(action: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.action = action
        self.content = content()
    }

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            content
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: taps)
    }
}
