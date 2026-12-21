import SwiftUI

struct SharedRow: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.docsCanvasRole) private var canvasRole
    let title: String
    let subtitle: String
    /// Who shared the document, when known. Leads the row as an `Avatar`; nil keeps the
    /// `DocIcon` so the row is never an empty circle (accesses not loaded, or offline).
    var sharedByName: String? = nil
    var memberNames: [String] = []
    /// Deleted on this device, waiting for the server to be told — struck through, with a
    /// delete glyph, and tapping offers the undo instead of opening the document.
    var pendingDelete: Bool = false
    /// The localized phrase for that state, resolved by the caller (this component takes no
    /// `LocalizationStore`) and folded into the composed label — the glyph itself is
    /// `accessibilityHidden`, so it is otherwise invisible to VoiceOver.
    var pendingDeleteLabel: String = ""
    /// The document open beside the list (Mac sidebar): a soft brand fill marks the row.
    var selected: Bool = false
    var onTap: (() -> Void)? = nil

    /// Same base and `relativeTo:` as `DocIcon`'s own scale, so the two leading states measure
    /// the same box at every Dynamic Type category.
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    var body: some View {
        let faces = sharedRowFaces(sharedByName: sharedByName, memberNames: memberNames)
        Button {
            onTap?()
        } label: {
            HStack(spacing: DocsSpacing.spaceSM) {
                // Both states occupy `DocIcon`'s tinted box (38pt at default size), so the row's
                // height and its text origin do not move when the enrichment lands. The avatar is
                // sized from that box at the row's scale and told not to scale again.
                if let leading = faces.leading {
                    Avatar(
                        name: leading, size: docIconBoxSize(scale: scale, tinted: true), scaleOverride: 1)
                } else {
                    DocIcon(emoji: nil, tinted: true)
                }

                VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                    Text(title)
                        .font(DocsFont.body)
                        .foregroundStyle(pendingDelete ? theme.colors.textTertiary : theme.colors.textPrimary)
                        .strikethrough(pendingDelete)
                        .lineLimit(
                            docRowTitleLineLimit(
                                hasDetailLine: false, isStacked: rowUsesStackedLayout(dynamicTypeSize),
                                inSidebar: canvasRole == .sidebar)
                        )

                    Text(subtitle)
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: DocsSpacing.spaceXS)

                if pendingDelete {
                    MaterialSymbol(.delete, size: 16)
                        .foregroundStyle(theme.colors.gray350)
                } else if !faces.trailing.isEmpty {
                    AvatarGroup(names: faces.trailing, size: 28, max: 3)
                }
            }
            .padding(.horizontal, DocsSpacing.spaceBase)
            .padding(.vertical, DocsSpacing.spaceSM - DocsSpacing.space4xs)
            .frame(minHeight: DocsSpacing.rowMinHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? theme.colors.brandFillSubtle : .clear,
                in: RoundedRectangle(cornerRadius: DocsRadius.md, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Collapse into a single button carrying the composed label. The avatar
        // group is otherwise dropped by `children: .ignore`, so its members are
        // folded into the label — the subtitle names the sharer, who is not repeated here.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            ([title] + (pendingDelete && !pendingDeleteLabel.isEmpty ? [pendingDeleteLabel] : [])
                + [subtitle] + (pendingDelete ? [] : faces.trailing)).joined(separator: ", ")
        )
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

#Preview("Light") {
    sharedRowPreview.environment(LocalizationStore())
}

#Preview("Dark") {
    sharedRowPreview.environment(LocalizationStore()).preferredColorScheme(.dark)
}

@MainActor private var sharedRowPreview: some View {
    VStack(spacing: 0) {
        SharedRow(
            title: "Q2 roadmap",
            subtitle: "Shared by Amandine Salambo · 2 days ago",
            sharedByName: "Amandine Salambo",
            memberNames: ["Amandine Salambo", "Charlie Saris", "Alfredo Levin", "Cam Moreau"]
        )
        // Enrichment not loaded: DocIcon fallback, same height.
        SharedRow(title: "Bibliography", subtitle: "Shared · Last week")
        SharedRow(title: "Open beside the Mac sidebar", subtitle: "Shared · Today", selected: true)
        SharedRow(
            title: "Meeting notes", subtitle: "Shared by Charlie Saris · Yesterday",
            sharedByName: "Charlie Saris", memberNames: ["Charlie Saris"])
        SharedRow(
            title: "Deleted while offline", subtitle: "Shared · Just now",
            memberNames: ["Amandine Salambo"], pendingDelete: true,
            pendingDeleteLabel: "Waiting to be deleted")
    }
    .background(DocsColor.surfacePage)
    .padding()
}
