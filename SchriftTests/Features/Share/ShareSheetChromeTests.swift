import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// The Mac-only Share and outline presentation rules, with the platform passed in so the iOS
/// test run covers both sides.
final class ShareSheetChromeTests: XCTestCase {
    func testTheMacUsesMenusAndACompactCopyLink() {
        let mac = shareSheetChrome(isMac: true)

        XCTAssertTrue(mac.usesMenus)
        XCTAssertEqual(mac.copyLinkSize, .medium)
        XCTAssertFalse(mac.copyLinkFullWidth)
        XCTAssertFalse(mac.copyLinkPill)
        XCTAssertFalse(mac.showsDragIndicator)
        XCTAssertFalse(mac.usesSheetDetents)
    }

    func testIPhoneAndIPadKeepTheSheetAsItWas() {
        let phone = shareSheetChrome(isMac: false)

        XCTAssertFalse(phone.usesMenus)
        XCTAssertEqual(phone.copyLinkSize, .large)
        XCTAssertTrue(phone.copyLinkFullWidth)
        XCTAssertTrue(phone.copyLinkPill)
        XCTAssertTrue(phone.showsDragIndicator)
        XCTAssertTrue(phone.usesSheetDetents)
    }

    /// **The roles a row offers are the access's own** (`set_role_to`), not the document's
    /// `accessesManage`: an owner may raise one member and not another, and a sub-document access
    /// may only ever be lowered. A pending invitation has no update-role endpoint at all.
    func testAnAccessOffersOnlyTheRolesItsOwnAbilitiesAllow() {
        let access = ShareMember.access(
            DocumentAccess(
                id: UUID(), user: nil, team: nil, role: .editor,
                abilities: DocumentAccessAbilities(destroy: true, setRoleTo: [.reader, .editor])))
        let invitation = ShareMember.invitation(
            Invitation(id: UUID(), email: "pending@example.com", role: .reader, isExpired: false))

        XCTAssertEqual(shareRoleChoices(for: access), [.reader, .editor])
        XCTAssertEqual(shareRoleChoices(for: invitation), [])
    }

    /// A member the server lets this account neither re-role nor remove gets no control, so the
    /// row shows a plain role rather than a pull-down that opens an empty menu.
    func testAMemberWithNoAbilitiesOffersNeitherRolesNorRemove() {
        let access = ShareMember.access(DocumentAccess(id: UUID(), user: nil, team: nil, role: .editor))

        XCTAssertEqual(shareRoleChoices(for: access), [])
        XCTAssertFalse(shareMemberOffersRemove(access, canManageAccesses: true))
    }

    /// Remove follows the access's own `destroy` — a document that lets this account manage
    /// accesses may still hold a member it may not remove — while an invitation, which carries no
    /// abilities of its own, falls back to `accessesManage`.
    func testRemoveFollowsTheAccessesDestroyAndAnInvitationsDocument() {
        let removable = ShareMember.access(
            DocumentAccess(
                id: UUID(), user: nil, team: nil, role: .editor,
                abilities: DocumentAccessAbilities(destroy: true)))
        let locked = ShareMember.access(
            DocumentAccess(
                id: UUID(), user: nil, team: nil, role: .owner,
                abilities: DocumentAccessAbilities(destroy: false)))
        let invitation = ShareMember.invitation(
            Invitation(id: UUID(), email: "pending@example.com", role: .reader, isExpired: false))

        XCTAssertTrue(shareMemberOffersRemove(removable, canManageAccesses: false))
        XCTAssertFalse(shareMemberOffersRemove(locked, canManageAccesses: true))
        XCTAssertTrue(shareMemberOffersRemove(invitation, canManageAccesses: true))
        XCTAssertFalse(shareMemberOffersRemove(invitation, canManageAccesses: false))
    }

    /// **The invite asks which role, instead of making everyone a Reader to promote after.**
    /// Owner is only there where the server allows it.
    func testTheInvitePickerOffersEveryRoleButOwnerIsOnlyWhereTheServerAllowsIt() {
        XCTAssertEqual(inviteRoleChoices(canGrantOwner: false), [.reader, .editor, .administrator])
        XCTAssertEqual(inviteRoleChoices(canGrantOwner: true), [.reader, .editor, .administrator, .owner])
    }

    func testLinkReachChoicesMatchTheDialog() {
        let choices = shareLinkReachChoices(currentReach: .restricted, currentRole: nil)
        XCTAssertEqual(choices.map(\.reach), [.restricted, .authenticated, .public])
        XCTAssertEqual(choices.map(\.role), [nil, .reader, .reader])
        XCTAssertEqual(
            choices.map(\.titleKey),
            [.reach_restricted, .share_reach_authenticated, .share_reach_public])
    }

    func testLinkReachChoicesPreserveCurrentRoleBetweenReachesThatCarryOne() {
        let fromAuthenticatedEditor = shareLinkReachChoices(currentReach: .authenticated, currentRole: .editor)
        XCTAssertEqual(fromAuthenticatedEditor.map(\.role), [nil, .editor, .editor])

        let fromPublicCommenter = shareLinkReachChoices(currentReach: .public, currentRole: .commenter)
        XCTAssertEqual(fromPublicCommenter.map(\.role), [nil, .commenter, .commenter])

        // Leaving restricted (which carries no link role) defaults to reader even if a stale role lingers.
        let fromRestricted = shareLinkReachChoices(currentReach: .restricted, currentRole: .editor)
        XCTAssertEqual(fromRestricted.map(\.role), [nil, .reader, .reader])

        // Missing role defaults to reader.
        let withoutRole = shareLinkReachChoices(currentReach: .public, currentRole: nil)
        XCTAssertEqual(withoutRole.map(\.role), [nil, .reader, .reader])
    }

    func testTheLinkRoleRowOffersReadAndEditAndNamesACommentLink() {
        XCTAssertEqual(shareLinkRoleChoices(currentRole: nil).map(\.role), [.reader, .editor])
        XCTAssertEqual(shareLinkRoleChoices(currentRole: .editor).map(\.role), [.reader, .editor])
        XCTAssertEqual(shareLinkRoleChoices(currentRole: .commenter).map(\.role), [.reader, .commenter, .editor])
        XCTAssertTrue(shareShowsLinkRole(reach: .public, canConfigureLink: true))
        XCTAssertTrue(shareShowsLinkRole(reach: .authenticated, canConfigureLink: true))
        XCTAssertFalse(shareShowsLinkRole(reach: .restricted, canConfigureLink: true))
        XCTAssertFalse(shareShowsLinkRole(reach: .public, canConfigureLink: false))
    }

    func testLinkConfigurationPermissionDefaultsToReadOnlyWhenUnknownOrDenied() {
        XCTAssertFalse(shareCanConfigureLink(abilities: nil))
        XCTAssertFalse(shareCanConfigureLink(abilities: DocumentAbilities()))

        var allowed = DocumentAbilities()
        allowed.linkConfiguration = true
        XCTAssertTrue(shareCanConfigureLink(abilities: allowed))

        XCTAssertEqual(shareLinkAccessControl(canConfigureLink: false, isMac: false), .readOnly)
        XCTAssertEqual(shareLinkAccessControl(canConfigureLink: false, isMac: true), .readOnly)
        XCTAssertEqual(shareLinkAccessControl(canConfigureLink: true, isMac: false), .button)
        XCTAssertEqual(shareLinkAccessControl(canConfigureLink: true, isMac: true), .menu)
    }

    /// Docs 6.2.0 denies `accesses_create` on a subpage while still granting `accesses_manage` so
    /// existing members can be managed; Docs 6.1.1 omits `accesses_create` and falls back to
    /// `accesses_manage`.
    func testInviteVisibilityFollowsAccessesCreateWhileMemberManagementStaysOnAccessesManage() throws {
        XCTAssertFalse(shareCanInvite(abilities: nil))

        let subpage = try JSONDecoder.docsAPI.decode(
            DocumentAbilities.self,
            from: Data(#"{"accesses_manage": true, "accesses_create": false}"#.utf8))
        XCTAssertFalse(shareCanInvite(abilities: subpage))
        let invitation = ShareMember.invitation(
            Invitation(id: UUID(), email: "pending@example.com", role: .reader, isExpired: false))
        XCTAssertTrue(shareMemberOffersRemove(invitation, canManageAccesses: subpage.accessesManage))

        let legacy = try JSONDecoder.docsAPI.decode(
            DocumentAbilities.self,
            from: Data(#"{"accesses_manage": true}"#.utf8))
        XCTAssertTrue(shareCanInvite(abilities: legacy))
    }

    func testLinkAccessInputLabelsStartWithTheVisibleReachText() {
        XCTAssertEqual(
            shareLinkAccessInputLabels(visibleReach: "Restricted", controlLabel: "Link access"),
            ["Restricted", "Link access"])
        XCTAssertEqual(
            shareLinkAccessInputLabels(visibleReach: "Link access", controlLabel: "Link access"),
            ["Link access"])
    }

    /// The link access is one bordered row on every platform — the Mac makes it a pull-down's
    /// label, iPhone and iPad the control that opens the dialog — so it keeps one 44pt target
    /// for the whole row rather than a pill the finger has to find.
    @MainActor
    func testTheLinkAccessRowIsOneRowMinHeightTallEverywhere() {
        let suiteName = "ShareSheetChromeTests.\(UUID().uuidString)"
        let loc = LocalizationStore(userDefaults: UserDefaults(suiteName: suiteName)!)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let host = UIHostingController(
            rootView: ShareLinkAccessRow(reach: .restricted).environment(loc))
        host.safeAreaRegions = []

        let fitted = host.sizeThatFits(in: CGSize(width: 300, height: CGFloat.greatestFiniteMagnitude))

        XCTAssertEqual(fitted.width, 300, accuracy: 0.5, "the row fills the sheet's column")
        XCTAssertGreaterThanOrEqual(fitted.height, DocsSpacing.rowMinHeight, "one 44pt target")
    }

    func testTheOutlineIsAPopoverOnlyOnTheMac() {
        XCTAssertTrue(DocumentOutlineLayout.usesPopover(isMac: true, isPad: false))
        XCTAssertTrue(DocumentOutlineLayout.usesPopover(isMac: false, isPad: true), "a form sheet covers the match")
        XCTAssertFalse(DocumentOutlineLayout.usesPopover(isMac: false, isPad: false))
        XCTAssertEqual(DocumentOutlineLayout.popoverWidth, 320)
        XCTAssertEqual(DocumentOutlineLayout.popoverHeight, 440)
        XCTAssertLessThan(
            DocumentOutlineLayout.popoverAnchor(isMac: true).x, 1,
            "macOS shows no popover anchored on the window's edge")
        XCTAssertEqual(DocumentOutlineLayout.popoverAnchor(isMac: false), .topTrailing)
    }
}
