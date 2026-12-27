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

/// The roles a member's pull-down offers: the ones the server lets this account set on
/// **that** member (`DocumentAccess.abilities.setRoleTo`). Per access, not per document — an
/// owner may raise one member and not another (a sub-document access may only be lowered), and
/// the server refuses a role it would not have offered. A pending invitation has no
/// update-role endpoint, so it offers none (only Remove).
func shareRoleChoices(for member: ShareMember) -> [DocumentRole] {
    guard case .access(let access) = member else { return [] }
    return access.abilities?.setRoleTo ?? []
}

/// Whether a member row offers Remove — again the access's own answer, not the document's: an
/// access only where its `destroy` says so, an invitation where the document lets this account
/// manage accesses, since an invitation carries no abilities of its own.
func shareMemberOffersRemove(_ member: ShareMember, canManageAccesses: Bool) -> Bool {
    switch member {
    case .access(let access): return access.abilities?.destroy == true
    case .invitation: return canManageAccesses
    }
}

/// The roles the invite picker offers. Somebody is no longer always made a **Reader** and
/// promoted afterwards: the role is chosen here and sent with the invitation.
///
/// Owner is offered only where the server allows it, which is when `canGrantOwner` holds —
/// only a document's owner may hand ownership on, and the request is refused otherwise.
func inviteRoleChoices(canGrantOwner: Bool) -> [DocumentRole] {
    canGrantOwner ? [.reader, .editor, .administrator, .owner] : [.reader, .editor, .administrator]
}

/// One link-access choice: the reach, the role it sets (restricted clears it) and its label.
struct ShareLinkReachChoice: Equatable {
    let reach: LinkReach
    let role: LinkRole?
    let titleKey: L10nKey
}

/// The link-access choices in the order the dialog and the Mac pull-down list them.
/// Moving between the two open reaches keeps the link's role, so a link set to editor on the web
/// is not silently downgraded. Opening a restricted document always starts at `.reader`; the row
/// below then offers editing.
func shareLinkReachChoices(currentReach: LinkReach, currentRole: LinkRole?) -> [ShareLinkReachChoice] {
    let carriedRole: LinkRole = currentReach == .restricted ? .reader : (currentRole ?? .reader)
    return [
        ShareLinkReachChoice(reach: .restricted, role: nil, titleKey: .reach_restricted),
        ShareLinkReachChoice(reach: .authenticated, role: carriedRole, titleKey: .share_reach_authenticated),
        ShareLinkReachChoice(reach: .public, role: carriedRole, titleKey: .share_reach_public),
    ]
}

/// One choice for what people with the link can do.
struct ShareLinkRoleChoice: Equatable {
    let role: LinkRole
    let titleKey: L10nKey
}

/// What the link lets people do, as the second link row offers it. Commenting is listed only while
/// it is the link's own role (set on the web), so that the row can name it.
func shareLinkRoleChoices(currentRole: LinkRole?) -> [ShareLinkRoleChoice] {
    let roles: [LinkRole] = currentRole == .commenter ? [.reader, .commenter, .editor] : [.reader, .editor]
    return roles.map { ShareLinkRoleChoice(role: $0, titleKey: shareLinkRoleTitleKey($0)) }
}

func shareLinkRoleTitleKey(_ role: LinkRole) -> L10nKey {
    switch role {
    case .reader: return .share_link_role_read
    case .commenter: return .share_link_role_comment
    case .editor: return .share_link_role_edit
    }
}

/// Whether the sheet asks what people with the link can do: only of a link that opens for someone.
func shareShowsLinkRole(reach: LinkReach, canConfigureLink: Bool) -> Bool {
    canConfigureLink && reach != .restricted
}

/// Whether this account may invite new members (`DocumentAbilities.accessesCreate`, which falls
/// back to `accessesManage` when absent on Docs 6.1.1). Unknown (no document detail yet) reads as
/// no.
func shareCanInvite(abilities: DocumentAbilities?) -> Bool {
    abilities?.accessesCreate == true
}

/// Whether this account may change link access. Unknown (no document detail yet) reads as no, as
/// the role controls do.
func shareCanConfigureLink(abilities: DocumentAbilities?) -> Bool {
    abilities?.linkConfiguration == true
}

/// How the Share sheet renders the link-access control across platforms and permissions.
enum ShareLinkAccessControl: Equatable {
    case readOnly
    case button
    case menu
}

func shareLinkAccessControl(canConfigureLink: Bool, isMac: Bool) -> ShareLinkAccessControl {
    guard canConfigureLink else { return .readOnly }
    return shareSheetChrome(isMac: isMac).usesMenus ? .menu : .button
}

/// Voice Control input labels for the link-access control: starts with the visible reach text so
/// saying "Tap Restricted" (or the current reach) matches, while keeping "Link access" reachable.
func shareLinkAccessInputLabels(visibleReach: String, controlLabel: String) -> [String] {
    visibleReach == controlLabel ? [visibleReach] : [visibleReach, controlLabel]
}

/// The Share sheet's chrome: the Mac uses pull-down menus, a compact Copy link and a
/// fixed 440×600 form sheet with no grabber; iPhone and iPad keep the sheet as it was.
struct ShareSheetChrome: Equatable {
    let usesMenus: Bool
    let copyLinkSize: ButtonSize
    let copyLinkFullWidth: Bool
    let copyLinkPill: Bool
    let showsDragIndicator: Bool
    let usesSheetDetents: Bool
}

func shareSheetChrome(isMac: Bool) -> ShareSheetChrome {
    ShareSheetChrome(
        usesMenus: isMac, copyLinkSize: isMac ? .medium : .large, copyLinkFullWidth: !isMac,
        copyLinkPill: !isMac, showsDragIndicator: !isMac, usesSheetDetents: !isMac)
}

/// Bounds the Share sheet's members list so a long list scrolls internally
/// instead of pushing the link section and Copy link button off screen.
///
/// The value is the reference height at the default text size (roughly five
/// rows); the view scales it with Dynamic Type so the list keeps showing about
/// as many members rather than collapsing to one at larger sizes.
enum ShareSheetLayout {
    static let membersMaxHeight: CGFloat = 208
    /// The Mac sheet's size.
    static let macWidth: CGFloat = 440
    static let macHeight: CGFloat = 600
}

/// The Share sheet's presentation: on the Mac a fixed 440×600 form sheet with no grabber;
/// iPhone and iPad keep the large detent and the drag indicator.
struct ShareSheetPresentation: ViewModifier {
    func body(content: Content) -> some View {
        let chrome = shareSheetChrome(isMac: DocsPlatform.isMac)
        if chrome.usesSheetDetents {
            content.presentationDetents([.large])
                .presentationDragIndicator(chrome.showsDragIndicator ? .visible : .hidden)
        } else {
            // A fixed height: the body ends in a ScrollView, whose ideal height would let `.fitted` clip it.
            content.frame(width: ShareSheetLayout.macWidth, height: ShareSheetLayout.macHeight)
                .presentationSizing(.fitted)
                .presentationDragIndicator(chrome.showsDragIndicator ? .visible : .hidden)
        }
    }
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
    /// Called when this account removed **its own** access and the page is no longer readable at
    /// all: the presenter leaves the page the way a deletion does, so the lists forget it too.
    var onAccessLost: ((_ pageIsStillReadable: Bool) -> Void)? = nil
    /// The document's `accessesManage`, governing management of existing accesses and pending
    /// invitations. Inviting new members is gated separately on `viewModel.canCreateAccesses`
    /// (`DocumentAbilities.accessesCreate`).
    var canManageAccesses: Bool = false
    /// The document's `linkConfiguration`. Someone without it sees the current reach as plain,
    /// non-interactive text rather than a control whose choices fail with an error.
    var canConfigureLink: Bool = false
    /// Whether the invite picker offers Owner: only an owner may grant it.
    var canGrantOwner: Bool = false
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalizationStore.self) private var loc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var memberPendingRoleChange: ShareMember?
    @State private var memberPendingRemoval: ShareMember?
    /// The person a role is being chosen for. Tapping a search result asks which role, instead
    /// of inviting them as a Reader and changing it afterwards.
    @State private var pendingInvitee: ShareInvitee?
    @State private var isChoosingLinkReach = false
    @State private var isChoosingLinkRole = false
    @ScaledMetric(relativeTo: .body) private var membersMaxHeight: CGFloat = ShareSheetLayout.membersMaxHeight

    private var chrome: ShareSheetChrome { shareSheetChrome(isMac: DocsPlatform.isMac) }

    var body: some View {
        // A flat, boxless sheet (handoff `Sheet`): a pinned `SheetHeader` over the
        // invite field and the scrollable body — no `NavigationStack`/"Done" nav
        // bar, no `ListSection` card, and no inter-row/section dividers, matching
        // the Options sheet. Section-label eyebrows carry the structure instead.
        VStack(spacing: 0) {
            SheetHeader(title: loc[.share_title], closeLabel: loc[.common_close], onClose: { dismiss() })
                .overlay {
                    if viewModel.isSaving {
                        ProgressView().accessibilityLabel(loc[.common_loading])
                    }
                }

            if viewModel.canCreateAccesses {
                DocsTextField(
                    text: $viewModel.searchQuery, placeholder: loc[.share_invite_placeholder],
                    icon: .person_add
                )
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.vertical, DocsSpacing.spaceSM)
            }

            if let errorKey = viewModel.errorKey {
                let error = loadErrorPresentation(for: errorKey)
                HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                    Text(loc[error.textKey])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                        .announcedToVoiceOver(loc[error.textKey], repeatInterval: 1)
                    Spacer(minLength: 0)
                    if error.canRetry {
                        // The Mac has no pull to refresh: the same load, as a button.
                        DocsButton(title: loc[.common_try_again], variant: .secondary, size: .small) {
                            Task { await viewModel.load() }
                        }
                    }
                }
                .padding(.horizontal, DocsSpacing.gutter)
            }

            ScrollView {
                if viewModel.canCreateAccesses,
                    !viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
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
            .disabled(viewModel.isSaving)
            // Unstructured so SwiftUI cancelling the action's own task cannot cancel the fetch.
            .refreshable { await Task { await viewModel.load() }.value }
        }
        .background(theme.colors.surfacePage)
        .presentationBackground(theme.colors.surfacePage)
        .task {
            await viewModel.load()
        }
        .task(id: viewModel.searchQuery) {
            await viewModel.search()
        }
        // Not a Mac menu: the person being invited is a row, not a pull-down, so the role is a
        // dialog on every platform — the same question the member row's control asks.
        .confirmationDialog(
            pendingInvitee.map { loc.format(.share_invite_role_title, $0.name) }
                ?? loc[.share_invite_role_title],
            isPresented: Binding(
                get: { pendingInvitee != nil },
                set: { if !$0 { pendingInvitee = nil } }
            ),
            presenting: pendingInvitee
        ) { invitee in
            ForEach(inviteRoleChoices(canGrantOwner: canGrantOwner), id: \.self) { role in
                Button(loc[roleTitleKey(role)]) {
                    Task { await viewModel.invite(invitee, role: role) }
                }
            }
        }
        .alert(
            memberPendingRemoval.map { loc.format(.share_remove_confirm_title, $0.displayName) } ?? "",
            isPresented: Binding(
                get: { memberPendingRemoval != nil },
                set: { if !$0 { memberPendingRemoval = nil } }
            ),
            presenting: memberPendingRemoval
        ) { member in
            Button(loc[.share_remove], role: .destructive) {
                Task {
                    switch await viewModel.removeMember(member, currentUserID: currentUserID) {
                    case .removed, .failed:
                        break
                    case .removedSelf(let pageIsStillReadable):
                        dismiss()
                        onAccessLost?(pageIsStillReadable)
                    }
                }
            }
            Button(loc[.common_cancel], role: .cancel) {}
        } message: { member in
            if shareMemberIsCurrentUser(member, currentUserID: currentUserID) {
                Text(loc[.share_remove_self_message])
            }
        }
        #if !targetEnvironment(macCatalyst)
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
                ForEach(shareRoleChoices(for: member), id: \.self) { role in
                    Button(loc[roleTitleKey(role)]) {
                        guard case .access(let access) = member else { return }
                        Task { await viewModel.updateRole(accessID: access.id, role: role) }
                    }
                }
                if shareMemberOffersRemove(member, canManageAccesses: canManageAccesses) {
                    Button(loc[.share_remove], role: .destructive) {
                        memberPendingRemoval = member
                    }
                }
            }
            .confirmationDialog(loc[.share_link_access], isPresented: $isChoosingLinkReach) {
                ForEach(
                    shareLinkReachChoices(currentReach: viewModel.linkReach, currentRole: viewModel.linkRole),
                    id: \.reach
                ) { choice in
                    Button(loc[choice.titleKey]) {
                        Task { await viewModel.updateLinkConfiguration(reach: choice.reach, role: choice.role) }
                    }
                }
            }
            .confirmationDialog(loc[.share_link_role], isPresented: $isChoosingLinkRole, titleVisibility: .visible) {
                linkRoleButtons
            }
        #endif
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
        if !viewModel.searchResults.isEmpty {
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
                        action: { pendingInvitee = .user(user) })
                }
            }
            .padding(.top, DocsSpacing.space3xs)
        } else if let email = viewModel.emailToInvite {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(loc[.share_add_people])
                    .padding(.horizontal, DocsSpacing.gutter)
                    .padding(.bottom, DocsSpacing.spaceXS)
                ListRow(
                    icon: .mail, title: loc.format(.share_invite_role_title, email),
                    subtitle: loc[.share_invite_email_hint], action: { pendingInvitee = .email(email) })
            }
            .padding(.top, DocsSpacing.space3xs)
        } else if viewModel.showsNoSearchResults {
            Text(loc[.share_no_people_found])
                .font(DocsFont.subhead)
                .foregroundStyle(theme.colors.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, DocsSpacing.spaceLG)
        }
    }

    private var copyLinkButton: some View {
        DocsButton(
            title: loc[.share_copy_link], variant: .secondary, color: .brand, size: chrome.copyLinkSize,
            icon: .link, fullWidth: chrome.copyLinkFullWidth, pill: chrome.copyLinkPill,
            isDisabled: shareURL == nil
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
            switch shareLinkAccessControl(canConfigureLink: canConfigureLink, isMac: DocsPlatform.isMac) {
            case .readOnly:
                linkReachReadOnly
            case .menu:
                linkReachMenu
            case .button:
                linkReachButton
            }
            if shareShowsLinkRole(reach: viewModel.linkReach, canConfigureLink: canConfigureLink) {
                linkRoleControl
            }
        }
    }

    private var linkRoleButtons: some View {
        ForEach(shareLinkRoleChoices(currentRole: viewModel.linkRole), id: \.role) { choice in
            Button(loc[choice.titleKey]) {
                Task { await viewModel.updateLinkConfiguration(reach: viewModel.linkReach, role: choice.role) }
            }
        }
    }

    /// What people with the link can do: the same control as the reach row above it, a pull-down on
    /// the Mac and a dialog elsewhere.
    @ViewBuilder private var linkRoleControl: some View {
        let label = loc[.share_link_role]
        let value = loc[shareLinkRoleTitleKey(viewModel.linkRole ?? .reader)]
        let row = ShareLinkRoleRow(label: label, value: value)
        Group {
            if DocsPlatform.isMac {
                Menu {
                    linkRoleButtons
                } label: {
                    row
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            } else {
                Button {
                    isChoosingLinkRole = true
                } label: {
                    row
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .accessibilityInputLabels([value, label])
    }

    private var visibleLinkReachLabel: String {
        loc[LinkReachPillStyleResolver.style(reach: viewModel.linkReach, theme: theme).labelKey]
    }

    private var linkReachReadOnly: some View {
        let style = LinkReachPillStyleResolver.style(reach: viewModel.linkReach, theme: theme)
        return HStack(spacing: DocsSpacing.spaceXS) {
            MaterialSymbol(style.icon, size: 18)
                .foregroundStyle(Color(lightHex: style.foregroundLightHex, darkHex: style.foregroundDarkHex))
            VStack(alignment: .leading, spacing: 0) {
                Text(loc[style.labelKey])
                    .docsScaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                    .foregroundStyle(theme.colors.textPrimary)
                Text(loc[style.hintKey])
                    .font(DocsFont.caption)
                    .foregroundStyle(theme.colors.textTertiary)
            }
        }
        .padding(.vertical, DocsSpacing.space2xs)
        .accessibilityElement(children: .combine)
    }

    /// The same bordered row the Mac's pull-down wears: the dialog iPhone and iPad open is the
    /// only difference, so the control looks the same on every platform.
    private var linkReachButton: some View {
        let visibleReach = visibleLinkReachLabel
        return Button {
            isChoosingLinkReach = true
        } label: {
            ShareLinkAccessRow(reach: viewModel.linkReach)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(loc[.share_change_link_access])
        .accessibilityValue(visibleReach)
        .accessibilityInputLabels(
            shareLinkAccessInputLabels(visibleReach: visibleReach, controlLabel: loc[.share_change_link_access]))
    }

    /// The Mac's link access is one pull-down control: the reach, its hint and the chevron in a
    /// single bordered row, with the same choices and actions as the dialog.
    private var linkReachMenu: some View {
        let visibleReach = visibleLinkReachLabel
        return Menu {
            ForEach(
                shareLinkReachChoices(currentReach: viewModel.linkReach, currentRole: viewModel.linkRole), id: \.reach
            ) { choice in
                Button(loc[choice.titleKey]) {
                    Task { await viewModel.updateLinkConfiguration(reach: choice.reach, role: choice.role) }
                }
            }
        } label: {
            ShareLinkAccessRow(reach: viewModel.linkReach)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(loc[.share_change_link_access])
        .accessibilityValue(visibleReach)
        .accessibilityInputLabels(
            shareLinkAccessInputLabels(visibleReach: visibleReach, controlLabel: loc[.share_change_link_access]))
    }

    private var membersSection: some View {
        VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
            if viewModel.showsLoadingPlaceholder {
                ShareMembersSkeleton()
            } else {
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
                        // Each row offers what the server says about *that* access: the roles it may
                        // be set to and whether it may be removed. Neither, and the role is plain
                        // text — which is also what a reader sees on every row.
                        let choices = shareRoleChoices(for: member)
                        let canRemove = shareMemberOffersRemove(member, canManageAccesses: canManageAccesses)
                        let offersControl = !choices.isEmpty || canRemove
                        ShareMemberRow(
                            name: member.displayName,
                            // A pending invite has no name, so displayName == email; drop
                            // the subtitle to avoid printing the email twice.
                            email: member.displayName == member.email ? "" : member.email,
                            role: shareRoleDisplayTitle(member.role, isPending: member.isPending, loc: loc),
                            isCurrentUser: shareMemberIsCurrentUser(member, currentUserID: currentUserID),
                            onTapRole: offersControl ? { memberPendingRoleChange = member } : nil,
                            roleChoices: choices.map {
                                ShareRoleChoice(role: $0, title: loc[roleTitleKey($0)])
                            },
                            onSelectRole: { role in
                                guard case .access(let access) = member else { return }
                                Task { await viewModel.updateRole(accessID: access.id, role: role) }
                            },
                            removeTitle: canRemove ? loc[.share_remove] : nil,
                            onRemove: { memberPendingRemoval = member }
                        )
                    }
                }
                .frame(maxHeight: membersMaxHeight)
            }
        }
        .animation(DocsMotion.animation(.snappy, reduceMotion: reduceMotion), value: viewModel.showsLoadingPlaceholder)
    }
}

/// The link access as one row — the reach, its hint and the chevron in a single bordered control,
/// `rowMinHeight` tall. The Mac makes it a pull-down `Menu`'s label and iPhone and iPad the
/// control that opens the dialog, so both platforms draw the same thing.
struct ShareLinkAccessRow: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    let reach: LinkReach

    var body: some View {
        let style = LinkReachPillStyleResolver.style(reach: reach, theme: theme)
        return HStack(spacing: DocsSpacing.spaceXS) {
            MaterialSymbol(style.icon, size: 18)
                .foregroundStyle(Color(lightHex: style.foregroundLightHex, darkHex: style.foregroundDarkHex))
            VStack(alignment: .leading, spacing: 0) {
                Text(loc[style.labelKey])
                    .docsScaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                    .foregroundStyle(theme.colors.textPrimary)
                Text(loc[style.hintKey])
                    .font(DocsFont.caption)
                    .foregroundStyle(theme.colors.textTertiary)
            }
            Spacer(minLength: DocsSpacing.spaceXS)
            MaterialSymbol(.unfold_more, size: 22)
                .foregroundStyle(theme.colors.gray300)
        }
        .padding(.horizontal, DocsSpacing.spaceSM)
        .padding(.vertical, DocsSpacing.spaceXS)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .background(theme.colors.surfaceSunken)
        .overlay(
            RoundedRectangle(cornerRadius: DocsRadius.md).strokeBorder(theme.colors.borderDefault, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: DocsRadius.md))
        .contentShape(Rectangle())
    }
}

/// What people with the link can do, on the same bordered ground as `ShareLinkAccessRow`.
private struct ShareLinkRoleRow: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let label: String
    let value: String

    var body: some View {
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: DocsSpacing.spaceXS))
        return HStack(spacing: DocsSpacing.spaceXS) {
            layout {
                Text(label)
                    .foregroundStyle(theme.colors.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(value)
                    .fontWeight(.semibold)
                    .foregroundStyle(theme.colors.textBrand)
            }
            .font(DocsFont.subhead)
            MaterialSymbol(.unfold_more, size: 22)
                .foregroundStyle(theme.colors.gray300)
        }
        .padding(.horizontal, DocsSpacing.spaceSM)
        .padding(.vertical, DocsSpacing.spaceXS)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        .background(theme.colors.surfaceSunken)
        .overlay(
            RoundedRectangle(cornerRadius: DocsRadius.md).strokeBorder(theme.colors.borderDefault, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: DocsRadius.md))
        .contentShape(Rectangle())
    }
}

/// Placeholder rows sized like `ShareMemberRow` while the first member fetch runs, so "Link access"
/// and "Copy link" hold their place instead of jumping down under a finger when members arrive.
private struct ShareMembersSkeleton: View {
    @Environment(LocalizationStore.self) private var loc
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    @ScaledMetric(relativeTo: .body) private var nameBarHeight: CGFloat = 14
    @ScaledMetric(relativeTo: .footnote) private var emailBarHeight: CGFloat = 11

    private static let nameFractions: [CGFloat] = [0.58, 0.44, 0.64]

    private var avatarSize: CGFloat { 40 * scale }

    var body: some View {
        VStack(alignment: .leading, spacing: DocsSpacing.space4xs) {
            Skeleton(width: 116, height: emailBarHeight)
            VStack(spacing: 0) {
                ForEach(Array(Self.nameFractions.enumerated()), id: \.offset) { _, fraction in
                    HStack(spacing: DocsSpacing.spaceSM) {
                        Skeleton(width: avatarSize, height: avatarSize, cornerRadius: avatarSize / 2)
                        VStack(alignment: .leading, spacing: DocsSpacing.space3xs) {
                            GeometryReader { proxy in
                                Skeleton(width: proxy.size.width * fraction, height: nameBarHeight)
                            }
                            .frame(height: nameBarHeight)
                            GeometryReader { proxy in
                                Skeleton(
                                    width: proxy.size.width * min(fraction + 0.18, 0.88), height: emailBarHeight)
                            }
                            .frame(height: emailBarHeight)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Skeleton(width: 56, height: nameBarHeight)
                    }
                    .padding(.horizontal, DocsSpacing.space3xs)
                    .padding(.vertical, DocsSpacing.spaceXS)
                    .frame(minHeight: DocsSpacing.rowMinHeight)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(loc[.common_loading])
    }
}

#Preview {
    ShareSheetView(
        viewModel: ShareViewModel(
            client: DocsAPIClient(baseURL: URL(string: "https://docs.llun.dev/api/v1.0/")!),
            documentID: UUID(),
            linkReach: .restricted,
            linkRole: nil,
            canCreateAccesses: true
        ),
        canManageAccesses: true,
        canConfigureLink: true,
        canGrantOwner: true
    )
    .environment(LocalizationStore())
}
