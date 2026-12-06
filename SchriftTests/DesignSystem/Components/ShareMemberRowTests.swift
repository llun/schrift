import XCTest

@testable import Schrift
@testable import SchriftCore

final class ShareMemberRowTests: XCTestCase {
    func testOnlyTheCurrentUserGetsTheYouSuffix() {
        XCTAssertEqual(shareMemberDisplaySuffix(isCurrentUser: true, youLabel: "(you)"), "(you)")
        XCTAssertNil(shareMemberDisplaySuffix(isCurrentUser: false, youLabel: "(you)"))
    }

    func testOnlyTheSignedInAccountsAccessIsTheCurrentUser() {
        let me = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let mine = ShareMember.access(
            DocumentAccess(
                id: UUID(), user: ShareUser(id: me, email: nil, fullName: nil, shortName: nil), team: nil,
                role: .editor))
        let theirs = ShareMember.access(
            DocumentAccess(
                id: UUID(), user: ShareUser(id: UUID(), email: nil, fullName: nil, shortName: nil), team: nil,
                role: .editor))
        let invitation = ShareMember.invitation(
            Invitation(id: UUID(), email: "pending@example.com", role: .reader, isExpired: false))

        XCTAssertTrue(shareMemberIsCurrentUser(mine, currentUserID: me))
        XCTAssertFalse(shareMemberIsCurrentUser(theirs, currentUserID: me))
        XCTAssertFalse(shareMemberIsCurrentUser(invitation, currentUserID: me))
        XCTAssertFalse(shareMemberIsCurrentUser(mine, currentUserID: nil))
    }
}
