import SwiftUI

/// Which adaptive token colors a row's title. A case, not a raw hex, so the
/// title stays dark-mode adaptive via `DocsColor` — resolving to a raw hex
/// here would lock the title to light mode via the non-adaptive `Color(hex:)`.
enum ListRowTitleColor: Equatable {
    case primary
    case danger
}

func listRowTitleColor(isDestructive: Bool) -> ListRowTitleColor {
    isDestructive ? .danger : .primary
}

struct ListRow: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.docsRowGutter) private var rowGutter
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    var icon: MaterialIcon? = nil
    /// A document's own leading emoji, shown in the icon slot instead of `icon`.
    var emoji: String? = nil
    let title: String
    var subtitle: String? = nil
    var value: String? = nil
    var showsChevron: Bool = false
    var isDestructive: Bool = false
    var action: (() -> Void)? = nil

    var body: some View {
        // Only interactive rows are buttons; static informational rows (no
        // action) render as plain views so VoiceOver doesn't announce an inert
        // button (mirrors the reference's `interactive` gating).
        if let action {
            Button(action: action) {
                // Without this the row's `Spacer` and padding are dead: a plain
                // button hit-tests the shape its label actually draws, so only
                // the icon and the text took the tap and the rest of a 44pt row
                // did nothing. These rows carry Delete document, Sign out and
                // both conflict-resolution choices, so the miss lands on exactly
                // the decisions worth getting right.
                rowContent.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(spacing: DocsSpacing.spaceSM) {
            if let emoji {
                // Sized from the scaled slot, at `DocIcon`'s emoji-to-glyph ratio, so it fills
                // the place the glyph it replaces would.
                Text(emoji)
                    .font(.system(size: iconWidth * 0.9))
                    .frame(width: iconWidth)
                    .accessibilityHidden(true)
            } else if let icon {
                MaterialSymbol(icon, size: 24)
                    .foregroundStyle(isDestructive ? theme.colors.danger : theme.colors.textSecondary)
                    .frame(width: iconWidth)
            }

            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(DocsFont.body)
                    .foregroundStyle(
                        listRowTitleColor(isDestructive: isDestructive) == .danger
                            ? theme.colors.danger : theme.colors.textPrimary)
                if let value, dynamicTypeSize.isAccessibilitySize {
                    Text(value)
                        .font(DocsFont.body)
                        .foregroundStyle(theme.colors.textSecondary)
                }
                if let subtitle {
                    Text(subtitle)
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.textTertiary)
                }
            }

            Spacer()

            if let value, !dynamicTypeSize.isAccessibilitySize {
                Text(value)
                    .font(DocsFont.body)
                    .foregroundStyle(theme.colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if showsChevron {
                MaterialSymbol(.chevron_right, size: 18)
                    .foregroundStyle(theme.colors.gray300)
            }
        }
        .padding(.horizontal, rowGutter)
        .padding(.vertical, DocsSpacing.spaceSM - DocsSpacing.space4xs)
        .frame(minHeight: DocsSpacing.rowMinHeight)
    }
}

#Preview {
    VStack(spacing: 0) {
        ListRow(icon: .push_pin, title: "Pin", value: "Pinned", showsChevron: false, action: {})
        ListRow(icon: .link, title: "Copy link", action: {})
        ListRow(emoji: "🚀", title: "Release checklist", action: {})
        ListRow(title: "Delete document", isDestructive: true, action: {})
    }
}
