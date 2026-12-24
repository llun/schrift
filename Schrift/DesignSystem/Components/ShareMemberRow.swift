import SwiftUI

/// Pure and testable: the *localized* "(you)" label is resolved by the caller
/// (from `LocalizationStore`) and passed in, so this only owns the
/// current-user branching, not the translation lookup — mirrors
/// `docRowAccessibilityLabel`.
func shareMemberDisplaySuffix(isCurrentUser: Bool, youLabel: String) -> String? {
    isCurrentUser ? youLabel : nil
}

/// Whether `member` is the signed-in account: an access whose user id matches it. A pending
/// invitation carries no account id, so it never is.
func shareMemberIsCurrentUser(_ member: ShareMember, currentUserID: UUID?) -> Bool {
    guard let currentUserID, case .access(let access) = member else { return false }
    return access.user?.id == currentUserID
}

/// VoiceOver label for a member's role control: includes the person's name so swiping across
/// role buttons still identifies whose role each button changes.
func shareMemberRoleAccessibilityLabel(name: String, roleLabel: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? roleLabel : "\(trimmed), \(roleLabel)"
}

/// Voice Control input labels for a member's role control: starts with the visible role text so
/// "Tap Administrator" works, followed by the full VoiceOver label.
func shareMemberRoleInputLabels(visibleRole: String, accessibilityLabel: String) -> [String] {
    visibleRole == accessibilityLabel ? [visibleRole] : [visibleRole, accessibilityLabel]
}

/// A role the Mac pull-down offers, with its localized title.
struct ShareRoleChoice: Identifiable {
    let role: DocumentRole
    let title: String
    var id: DocumentRole { role }
}

struct ShareMemberRow: View {
    @Environment(\.docsTheme) private var theme
    let name: String
    let email: String
    var role: String = "Reader"
    var isCurrentUser: Bool = false
    var onTapRole: (() -> Void)? = nil
    /// The Mac pull-down's roles and Remove; iPhone and iPad keep the button + dialog.
    var roleChoices: [ShareRoleChoice] = []
    var onSelectRole: ((DocumentRole) -> Void)? = nil
    var removeTitle: String? = nil
    var onRemove: (() -> Void)? = nil

    @Environment(LocalizationStore.self) private var loc
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// At accessibility sizes the row gives each part its own line: a name, an email and a
    /// role sharing one line overlap or clip (the role button is a fixed 44pt target, and the
    /// email truncates to nothing). `rowUsesStackedLayout` is the shared predicate.
    private var isStacked: Bool { rowUsesStackedLayout(dynamicTypeSize) }

    var body: some View {
        Group {
            if isStacked {
                VStack(alignment: .leading, spacing: DocsSpacing.space2xs) {
                    identity
                    roleControl
                }
            } else {
                HStack(spacing: DocsSpacing.spaceSM) {
                    identity
                    roleControl
                }
            }
        }
        .padding(.horizontal, DocsSpacing.space3xs)
        .padding(.vertical, DocsSpacing.spaceXS)
    }

    private var identity: some View {
        let nameLayout =
            isStacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: DocsSpacing.space2xs))
        return HStack(spacing: DocsSpacing.spaceSM) {
            Avatar(name: name, size: 40)

            VStack(alignment: .leading, spacing: 0) {
                nameLayout {
                    Text(name)
                        .docsScaledFont(size: 16, weight: .semibold, relativeTo: .callout)
                        .foregroundStyle(theme.colors.textPrimary)
                        .lineLimit(docRowTitleLineLimit(hasDetailLine: false, isStacked: isStacked))
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                    if let suffix = shareMemberDisplaySuffix(isCurrentUser: isCurrentUser, youLabel: loc[.common_you]) {
                        Text(suffix)
                            .font(DocsFont.caption)
                            .foregroundStyle(theme.colors.textTertiary)
                    }
                }
                if !email.isEmpty {
                    Text(email)
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.textTertiary)
                        // Its own line can wrap; sharing one with the name, it must not push it.
                        .lineLimit(isStacked ? nil : 1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Whether this row offers anything beyond the role itself. A member the server lets this
    /// account neither re-role nor remove gets no control at all, so the role reads as plain text
    /// rather than a pull-down that opens an empty menu.
    private var offersRoleControl: Bool {
        onTapRole != nil || !roleChoices.isEmpty || removeTitle != nil
    }

    @ViewBuilder
    private var roleControl: some View {
        let roleA11yLabel = shareMemberRoleAccessibilityLabel(
            name: name, roleLabel: loc.format(.sharemember_role_a11y, role))
        let roleInputLabels = shareMemberRoleInputLabels(visibleRole: role, accessibilityLabel: roleA11yLabel)
        if !offersRoleControl {
            roleText
        } else if DocsPlatform.isMac, !roleChoices.isEmpty || removeTitle != nil {
            Menu {
                ForEach(roleChoices) { choice in
                    Button(choice.title) { onSelectRole?(choice.role) }
                }
                if let removeTitle {
                    Divider()
                    Button(removeTitle, role: .destructive) { onRemove?() }
                }
            } label: {
                roleLabel
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel(roleA11yLabel)
            .accessibilityInputLabels(roleInputLabels)
            .accessibilityHint(loc[.sharemember_role_hint])
        } else {
            Button(action: { onTapRole?() }) {
                roleLabel
            }
            .accessibilityLabel(roleA11yLabel)
            .accessibilityInputLabels(roleInputLabels)
            .accessibilityHint(loc[.sharemember_role_hint])
        }
    }

    private var roleLabel: some View {
        HStack(spacing: DocsSpacing.space4xs) {
            roleText
            MaterialSymbol(.expand_more, size: 18)
                .foregroundStyle(theme.colors.textSecondary)
        }
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .contentShape(Rectangle())
    }

    private var roleText: some View {
        Text(role)
            .docsScaledFont(size: 14, weight: .medium, relativeTo: .subheadline)
            .foregroundStyle(theme.colors.textSecondary)
    }
}

#Preview {
    VStack(spacing: 0) {
        ShareMemberRow(
            name: "Camille Moreau", email: "camille.moreau@beta.gouv.fr", role: "Admin", isCurrentUser: true,
            onTapRole: {})
        ShareMemberRow(name: "Alfredo Levin", email: "alfredo.levin@test.gouv.fr", role: "Editor", onTapRole: {})
        // The row someone who may not manage the document's accesses sees: no control at all.
        ShareMemberRow(name: "Desirae Dokidis", email: "desirae.dokidis@gmail.com", role: "Reader")
    }
    .environment(LocalizationStore())
}
