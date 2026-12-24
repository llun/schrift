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
    /// The document open beside the list (iPad and Mac sidebar): the sidebar's selection fill marks
    /// the row.
    var selected: Bool = false
    var onTap: (() -> Void)? = nil

    /// Same base and `relativeTo:` as `DocIcon`'s own scale, so the two leading states measure
    /// the same box at every Dynamic Type category.
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    private var isStacked: Bool { rowUsesStackedLayout(dynamicTypeSize) }

    /// The sidebar's own selection token, as `DocRow` does: `brandFillSubtle` is that canvas's
    /// `surfaceSunken` on Mist and Paper, so the row would be invisible there.
    private var selectedFill: Color {
        guard selected else { return .clear }
        return canvasRole == .sidebar ? theme.colors.sidebarSelection : theme.colors.brandFillSubtle
    }

    var body: some View {
        let faces = sharedRowFaces(sharedByName: sharedByName, memberNames: memberNames)
        Button {
            onTap?()
        } label: {
            // At accessibility sizes the people and the two-line subtitle no longer fit beside the
            // title, so they take their own lines rather than truncating (`rowUsesStackedLayout`).
            HStack(alignment: isStacked ? .top : .center, spacing: DocsSpacing.spaceSM) {
                leading(faces)

                if isStacked {
                    VStack(alignment: .leading, spacing: DocsSpacing.space2xs) {
                        titleLabel
                        subtitleLabel
                        trailing(faces)
                    }
                    Spacer(minLength: 0)
                } else {
                    VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
                        titleLabel
                        subtitleLabel
                    }
                    Spacer(minLength: DocsSpacing.spaceXS)
                    trailing(faces)
                }
            }
            .padding(.horizontal, DocsSpacing.spaceSM)
            .padding(.vertical, DocsSpacing.spaceSM - DocsSpacing.space4xs)
            .frame(minHeight: DocsSpacing.rowMinHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selectedFill,
                in: RoundedRectangle(cornerRadius: DocsRadius.md, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Collapse into a single button carrying the composed label. The avatar
        // group is otherwise dropped by `children: .ignore`, so its members are
        // folded into the label — the subtitle names the sharer, who is not repeated here.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(faces))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        // The label above is a sentence; Voice Control needs the row's name to open it by.
        .accessibilityInputLabels([title])
        // `.ignore` drops the button's own action, which Switch Control needs.
        .accessibilityAction { onTap?() }
    }

    private func accessibilityLabel(_ faces: SharedRowFaces) -> String {
        let state = pendingDelete && !pendingDeleteLabel.isEmpty ? [pendingDeleteLabel] : []
        let people = pendingDelete ? [] : faces.trailing
        return ([title] + state + [subtitle] + people).joined(separator: ", ")
    }

    /// Both leading states occupy `DocIcon`'s tinted box (38pt at default size), so the row's
    /// height and its text origin do not move when the enrichment lands. The avatar is sized from
    /// that box at the row's scale and told not to scale again.
    @ViewBuilder
    private func leading(_ faces: SharedRowFaces) -> some View {
        if let name = faces.leading {
            Avatar(name: name, size: docIconBoxSize(scale: scale, tinted: true), scaleOverride: 1)
        } else {
            DocIcon(emoji: nil, tinted: true)
        }
    }

    private var titleLabel: some View {
        Text(title)
            .font(DocsFont.body)
            .foregroundStyle(pendingDelete ? theme.colors.textTertiary : theme.colors.textPrimary)
            .strikethrough(pendingDelete)
            .lineLimit(
                docRowTitleLineLimit(hasDetailLine: false, isStacked: isStacked, inSidebar: canvasRole == .sidebar))
    }

    /// The subtitle carries the row's date at its **end**, so it wraps to two lines rather than
    /// truncating: one line cut the date off first, which is the part being looked for. On a
    /// selected row it takes the ink that reads on the selection fill — `textTertiary` is under
    /// 4.5:1 there.
    private var subtitleLabel: some View {
        Text(subtitle)
            .font(DocsFont.footnote)
            .foregroundStyle(selected ? theme.colors.sidebarSelectionDateInk : theme.colors.textTertiary)
            .lineLimit(2)
    }

    /// The trailing state: a queued deletion's glyph, or the rest of the document's people.
    @ViewBuilder
    private func trailing(_ faces: SharedRowFaces) -> some View {
        if pendingDelete {
            MaterialSymbol(.delete, size: 16)
                .foregroundStyle(theme.colors.gray350)
        } else if !faces.trailing.isEmpty {
            AvatarGroup(names: faces.trailing, size: 28, max: 3)
        }
    }
}

#Preview("Light") {
    sharedRowPreview.environment(LocalizationStore())
}

#Preview("Dark") {
    sharedRowPreview.environment(LocalizationStore()).preferredColorScheme(.dark)
}

/// The stacked layout, which only appears at accessibility text sizes: the people and the subtitle
/// take their own lines instead of truncating.
#Preview("Accessibility size") {
    sharedRowPreview.environment(LocalizationStore()).dynamicTypeSize(.accessibility3)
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
