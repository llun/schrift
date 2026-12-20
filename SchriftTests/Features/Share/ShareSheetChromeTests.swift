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

    func testOnlyAnAccessOffersRoleChoices() {
        let access = ShareMember.access(DocumentAccess(id: UUID(), user: nil, team: nil, role: .editor))
        let invitation = ShareMember.invitation(
            Invitation(id: UUID(), email: "pending@example.com", role: .reader, isExpired: false))

        XCTAssertEqual(shareRoleChoices(for: access), [.reader, .commenter, .editor, .administrator])
        XCTAssertEqual(shareRoleChoices(for: invitation), [])
    }

    /// **The invite asks which role, instead of making everyone a Reader to promote after.**
    /// Owner is only there where the server allows it.
    func testTheInvitePickerOffersEveryRoleButOwnerIsOnlyWhereTheServerAllowsIt() {
        XCTAssertEqual(inviteRoleChoices(canGrantOwner: false), [.reader, .editor, .administrator])
        XCTAssertEqual(inviteRoleChoices(canGrantOwner: true), [.reader, .editor, .administrator, .owner])
    }

    func testLinkReachChoicesMatchTheDialog() {
        XCTAssertEqual(shareLinkReachChoices.map(\.reach), [.restricted, .authenticated, .public])
        XCTAssertEqual(shareLinkReachChoices.map(\.role), [nil, .reader, .reader])
        XCTAssertEqual(
            shareLinkReachChoices.map(\.titleKey),
            [.reach_restricted, .share_reach_authenticated, .share_reach_public])
    }

    func testTheOutlineIsAPopoverOnlyOnTheMac() {
        XCTAssertTrue(DocumentOutlineLayout.usesPopover(isMac: true))
        XCTAssertFalse(DocumentOutlineLayout.usesPopover(isMac: false))
        XCTAssertEqual(DocumentOutlineLayout.popoverWidth, 320)
        XCTAssertEqual(DocumentOutlineLayout.popoverHeight, 440)
    }
}
