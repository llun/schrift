import SwiftUI

/// Maps a role to the localized key that names it. Exhaustive over
/// `DocumentRole` because a document's owner can appear in the members list.
func roleTitleKey(_ role: DocumentRole) -> L10nKey {
    switch role {
    case .reader: return .share_role_reader
    case .commenter: return .share_role_commenter
    case .editor: return .share_role_editor
    case .administrator: return .share_role_administrator
    case .owner: return .share_role_owner
    }
}

@MainActor
func shareRoleDisplayTitle(_ role: DocumentRole, isPending: Bool, loc: LocalizationStore) -> String {
    let base = loc[roleTitleKey(role)]
    return isPending ? loc.format(.share_role_pending, base) : base
}

/// Bounds the Share sheet's members list so a long list scrolls internally
/// instead of pushing the link section and Copy link button off screen.
///
/// The value is the reference height at the default text size (roughly five
/// rows); the view scales it with Dynamic Type so the list keeps showing about
/// as many members rather than collapsing to one at larger sizes.
enum ShareSheetLayout {
    static let membersMaxHeight: CGFloat = 208
}

struct ShareSheetView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: ShareViewModel
    var shareURL: URL? = nil
    /// The signed-in account, so its own row reads "(you)".
    var currentUserID: UUID? = nil
    /// Called when the link reached the pasteboard — the presenter confirms it,
    /// since this sheet dismisses itself.
    var onLinkCopied: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalizationStore.self) private var loc

    @State private var memberPendingRoleChange: ShareMember?
    @State private var isChoosingLinkReach = false
    @ScaledMetric(relativeTo: .body) private var membersMaxHeight: CGFloat = ShareSheetLayout.membersMaxHeight

    var body: some View {
        // A flat, boxless sheet (handoff `Sheet`): a pinned `SheetHeader` over the
        // invite field and the scrollable body — no `NavigationStack`/"Done" nav
        // bar, no `ListSection` card, and no inter-row/section dividers, matching
        // the Options sheet. Section-label eyebrows carry the structure instead.
        VStack(spacing: 0) {
            SheetHeader(title: loc[.share_title], closeLabel: loc[.common_close], onClose: { dismiss() })

            DocsTextField(
                text: $viewModel.searchQuery, placeholder: loc[.share_invite_placeholder],
                icon: .person_add
            )
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.vertical, DocsSpacing.spaceSM)

            if let errorKey = viewModel.errorKey {
                Text(loc[errorKey])
                    .font(DocsFont.footnote)
                    .foregroundStyle(theme.colors.danger)
                    .padding(.horizontal, DocsSpacing.gutter)
                    .announcedToVoiceOver(loc[errorKey])
            }

            ScrollView {
                if !viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchResultsSection
                } else {
                    VStack(alignment: .leading, spacing: DocsSpacing.spaceBase) {
                        membersSection
                        linkSection
                        copyLinkButton
                    }
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.top, DocsSpacing.space3xs)
                }
            }
            // Unstructured so SwiftUI cancelling the action's own task cannot cancel the fetch.
            .refreshable { await Task { await viewModel.load() }.value }
        }
        .background(theme.colors.surfacePage)
        .task {
            await viewModel.load()
        }
        .task(id: viewModel.searchQuery) {
            await viewModel.search()
        }
        .confirmationDialog(
            loc[.share_change_role],
            isPresented: Binding(
                get: { memberPendingRoleChange != nil },
                set: { if !$0 { memberPendingRoleChange = nil } }
            ),
            presenting: memberPendingRoleChange
        ) { member in
            // Role changes only apply to existing accesses; pending invitations
            // have no update-role endpoint, so offering role buttons there would
            // be dead UI. Show only "Remove" for invitations.
            if case .access(let access) = member {
                ForEach([DocumentRole.reader, .commenter, .editor, .administrator], id: \.self) { role in
                    Button(loc[roleTitleKey(role)]) {
                        Task { await viewModel.updateRole(accessID: access.id, role: role) }
                    }
                }
            }
            Button(loc[.share_remove], role: .destructive) {
                Task { await viewModel.removeMember(member) }
            }
        }
        .confirmationDialog(loc[.share_link_access], isPresented: $isChoosingLinkReach) {
            Button(loc[.reach_restricted]) {
                Task { await viewModel.updateLinkConfiguration(reach: .restricted, role: nil) }
            }
            Button(loc[.share_reach_authenticated]) {
                Task { await viewModel.updateLinkConfiguration(reach: .authenticated, role: .reader) }
            }
            Button(loc[.share_reach_public]) {
                Task { await viewModel.updateLinkConfiguration(reach: .public, role: .reader) }
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(DocsFont.footnote)
            .docsTracking(DocsTypographySpec.footnote, DocsTracking.eyebrow)
            .foregroundStyle(theme.colors.textTertiary)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        if viewModel.searchResults.isEmpty {
            Text(loc[.share_no_people_found])
                .font(DocsFont.subhead)
                .foregroundStyle(theme.colors.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, DocsSpacing.spaceLG)
        } else {
            // A flat, boxless list (like the Options sheet): the eyebrow label,
            // then `ListRow`s drawn directly on the page surface — no card, no
            // inter-row dividers. `ListRow` supplies its own gutter, so only the
            // label is padded.
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(loc[.share_add_people])
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.bottom, DocsSpacing.spaceXS)
                ForEach(viewModel.searchResults, id: \.id) { user in
                    ListRow(
                        title: user.fullName, subtitle: user.email,
                        action: {
                            Task { await viewModel.invite(user: user, role: .reader) }
                        })
                }
            }
            .padding(.top, DocsSpacing.space3xs)
        }
    }

    private var copyLinkButton: some View {
        DocsButton(
            title: loc[.share_copy_link], variant: .secondary, color: .brand, size: .large, icon: .link,
            fullWidth: true, pill: true, isDisabled: shareURL == nil
        ) {
            guard let shareURL else { return }
            UIPasteboard.general.string = shareURL.absoluteString
            onLinkCopied?()
            dismiss()
        }
        .padding(.bottom, DocsSpacing.spaceBase)
    }

    private var linkSection: some View {
        VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
            sectionLabel(loc[.share_link_parameters])
            HStack {
                LinkReachPill(reach: viewModel.linkReach, showsHint: true)
                Spacer()
                MaterialSymbol(.unfold_more, size: 22)
                    .foregroundStyle(theme.colors.gray300)
            }
            .frame(minHeight: DocsSpacing.rowMinHeight)
            .contentShape(Rectangle())
            .onTapGesture { isChoosingLinkReach = true }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(loc[.share_change_link_access])
            .accessibilityValue(
                loc[LinkReachPillStyleResolver.style(reach: viewModel.linkReach, theme: theme).labelKey])
        }
    }

    private var membersSection: some View {
        VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
            if viewModel.showsMemberCount {
                sectionLabel(
                    loc.plural(
                        viewModel.members.count, one: .share_members_one, other: .share_members_other,
                        two: .share_members_two, few: .share_members_few)
                )
            }
            // Bounded so a long members list scrolls on its own — the invite
            // field stays pinned above, and the link section + Copy link
            // button (outside this inner scroll) stay reachable below it.
            ScrollView {
                ForEach(viewModel.members) { member in
                    ShareMemberRow(
                        name: member.displayName,
                        // A pending invite has no name, so displayName == email; drop
                        // the subtitle to avoid printing the email twice.
                        email: member.displayName == member.email ? "" : member.email,
                        role: shareRoleDisplayTitle(member.role, isPending: member.isPending, loc: loc),
                        isCurrentUser: shareMemberIsCurrentUser(member, currentUserID: currentUserID),
                        onTapRole: { memberPendingRoleChange = member }
                    )
                }
            }
            .frame(maxHeight: membersMaxHeight)
        }
    }
}

#Preview {
    ShareSheetView(
        viewModel: ShareViewModel(
            client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!),
            documentID: UUID(),
            linkReach: .restricted,
            linkRole: nil
        )
    )
    .environment(LocalizationStore())
}
