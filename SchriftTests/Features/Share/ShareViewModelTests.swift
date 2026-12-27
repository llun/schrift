import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class ShareViewModelTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeViewModel(
        linkReach: LinkReach = .restricted, linkRole: LinkRole? = nil, canCreateAccesses: Bool = false
    ) -> ShareViewModel {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        return ShareViewModel(
            client: client, documentID: documentID, linkReach: linkReach, linkRole: linkRole,
            canCreateAccesses: canCreateAccesses)
    }

    // The accesses `list` action is not paginated — the backend returns a bare
    // JSON array, not a `{count, results}` envelope. (Invitations are paginated.)
    private static let accessesFixture = """
        [
            {"id": "22222222-2222-4222-8222-222222222222", "document": {"id": "11111111-1111-4111-8111-111111111111", "path": "0001", "depth": 1}, "user": {"id": "33333333-3333-4333-8333-333333333333", "email": "member@example.com", "full_name": "Member One", "short_name": "Member", "language": "en-us", "is_first_connection": false}, "team": "", "role": "editor", "abilities": {}, "max_ancestors_role": null, "max_role": "editor"}
        ]
        """.data(using: .utf8)!

    private static let invitationsFixture = """
        {"count": 1, "next": null, "previous": null, "results": [
            {"id": "44444444-4444-4444-8444-444444444444", "abilities": {}, "created_at": "2026-01-15T10:30:00Z", "email": "pending@example.com", "document": "11111111-1111-4111-8111-111111111111", "role": "reader", "issuer": "33333333-3333-4333-8333-333333333333", "is_expired": false}
        ]}
        """.data(using: .utf8)!

    func testLoadMergesAccessesAndInvitations() async {
        let viewModel = makeViewModel()
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if path.contains("invitations") {
                return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.members.count, 2)
        XCTAssertFalse(viewModel.members[0].isPending)
        XCTAssertTrue(viewModel.members[1].isPending)
        XCTAssertNil(viewModel.errorKey)
    }

    func testSearchWithEmptyQueryClearsResults() async {
        let viewModel = makeViewModel()
        viewModel.searchQuery = "   "

        await viewModel.search()

        XCTAssertTrue(viewModel.searchResults.isEmpty)
    }

    /// The sheet's controls wait on `isSaving`, so it must hold for the whole change, reload
    /// included, and always end.
    func testAChangeIsSavingUntilItsAnswerIsOnScreen() async {
        let viewModel = makeViewModel()
        let answer = DispatchSemaphore(value: 0)
        MockURLProtocol.stubHandler = { _ in
            _ = answer.wait(timeout: .now() + 5)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        XCTAssertFalse(viewModel.isSaving)
        let change = Task { await viewModel.updateRole(accessID: UUID(), role: .reader) }
        await waitUntil { viewModel.isSaving }
        XCTAssertTrue(viewModel.isSaving)
        answer.signal()
        await change.value
        XCTAssertFalse(viewModel.isSaving, "a refused change gives the controls back")
        XCTAssertEqual(viewModel.errorKey, .share_error_update_role)
    }

    func testInviteCallsCreateAccessThenReloads() async {
        let viewModel = makeViewModel()
        let log = RequestRecorder()
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            if request.httpMethod == "POST" {
                let body = """
                    {"id": "55555555-5555-4555-8555-555555555555", "document": {"id": "11111111-1111-4111-8111-111111111111", "path": "0001", "depth": 1}, "user": {"id": "66666666-6666-4666-8666-666666666666", "email": "new@example.com", "full_name": "New", "short_name": "New", "language": "en-us", "is_first_connection": false}, "team": "", "role": "reader", "abilities": {}, "max_ancestors_role": null, "max_role": "reader"}
                    """.data(using: .utf8)!
                return .init(statusCode: 201, headers: [:], body: body, error: nil)
            }
            if request.url?.path.contains("invitations") == true {
                return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
        }
        let user = UserSearchResult(
            id: UUID(uuidString: "66666666-6666-4666-8666-666666666666")!, email: "new@example.com", fullName: "New",
            shortName: "New")

        await viewModel.invite(.user(user), role: .reader)

        XCTAssertTrue(log.methods.contains("POST"))
        XCTAssertTrue(log.methods.contains("GET"))
        XCTAssertNil(viewModel.errorKey)
    }

    /// **The chosen role is what the invite sends.** It used to be hardcoded to `reader` on the
    /// way in, which meant promoting every person afterwards — so this reads the POST body, not
    /// just that one was made.
    func testInviteSendsTheChosenRoleRatherThanAlwaysReader() async {
        let viewModel = makeViewModel()
        let posted = PostedAccessBody()
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        MockURLProtocol.stubHandler = { request in
            if request.httpMethod == "POST" {
                posted.record(request)
                return .init(statusCode: 201, headers: [:], body: accesses, error: nil)
            }
            if request.url?.path.contains("invitations") == true {
                return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
        }
        let user = UserSearchResult(
            id: UUID(uuidString: "66666666-6666-4666-8666-666666666666")!, email: "new@example.com", fullName: "New",
            shortName: "New")

        await viewModel.invite(.user(user), role: .administrator)

        XCTAssertEqual(posted.role, "administrator")
        XCTAssertEqual(posted.userID, "66666666-6666-4666-8666-666666666666")
    }

    func testRemoveMemberDeletesAccessThenReloads() async {
        let viewModel = makeViewModel()
        let log = RequestRecorder()
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            if request.httpMethod == "DELETE" {
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if request.url?.path.contains("invitations") == true {
                return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
        }
        let access = DocumentAccess(
            id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!, user: nil, team: nil, role: .editor)

        _ = await viewModel.removeMember(.access(access), currentUserID: nil)

        XCTAssertTrue(log.methods.contains("DELETE"))
    }

    func testUpdateLinkConfigurationUpdatesLocalState() async {
        let viewModel = makeViewModel(linkReach: .restricted, linkRole: nil)
        let responseBody = #"{"link_reach": "authenticated", "link_role": "reader"}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: responseBody, error: nil) }

        await viewModel.updateLinkConfiguration(reach: .authenticated, role: .reader)

        XCTAssertEqual(viewModel.linkReach, .authenticated)
        XCTAssertEqual(viewModel.linkRole, .reader)
        XCTAssertNil(viewModel.errorKey)
    }

    func testTheServersLinkAccessIsAdoptedUntilItIsChangedHere() async {
        let viewModel = makeViewModel(linkReach: .restricted, linkRole: nil)
        viewModel.adoptServerLink(reach: .public, role: .editor)
        XCTAssertEqual(viewModel.linkReach, .public)
        XCTAssertEqual(viewModel.linkRole, .editor)

        let responseBody = #"{"link_reach": "authenticated", "link_role": "reader"}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: responseBody, error: nil) }
        await viewModel.updateLinkConfiguration(reach: .authenticated, role: .reader)
        viewModel.adoptServerLink(reach: .public, role: .editor)
        XCTAssertEqual(viewModel.linkReach, .authenticated, "a late answer does not undo the change")
        XCTAssertEqual(viewModel.linkRole, .reader)
    }

    /// The sheet opens with a list row's link access, which may be old.
    func testLoadReadsTheLinkAccessAgain() async {
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        let detail = Data(
            #"""
            {"id": "11111111-1111-4111-8111-111111111111", "title": "Notes", "excerpt": null, "abilities": {},
             "computed_link_reach": "public", "computed_link_role": "reader", "created_at": "2026-01-15T10:30:00Z",
             "creator": null, "depth": 1, "link_role": "reader", "link_reach": "public", "numchild": 0,
             "path": "0001", "updated_at": "2026-01-15T10:30:00Z", "user_role": "reader"}
            """#.utf8)
        let restricted = Data(#"{"link_reach": "restricted", "link_role": null}"#.utf8)
        for detailStatus in [200, 500] {
            let viewModel = makeViewModel(linkReach: .restricted, linkRole: nil)
            MockURLProtocol.stubHandler = { request in
                let path = request.url?.path ?? ""
                if path.contains("invitations") {
                    return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
                }
                if path.contains("accesses") {
                    return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
                }
                if path.contains("link-configuration") {
                    return .init(statusCode: 200, headers: [:], body: restricted, error: nil)
                }
                return .init(statusCode: detailStatus, headers: [:], body: detail, error: nil)
            }

            await viewModel.load()

            XCTAssertEqual(viewModel.linkReach, detailStatus == 200 ? .public : .restricted)
            XCTAssertEqual(viewModel.linkRole, detailStatus == 200 ? .reader : nil)
            XCTAssertEqual(viewModel.members.count, 2)
            XCTAssertNil(viewModel.errorKey, "the members loaded, so a failed detail says nothing")

            // The sheet's model outlives it: a change made here does not hide a later one made elsewhere.
            if detailStatus == 200 {
                await viewModel.updateLinkConfiguration(reach: .restricted, role: nil)
                XCTAssertEqual(viewModel.linkReach, .restricted)
                await viewModel.load()
                XCTAssertEqual(viewModel.linkReach, .public)
            }
        }
    }

    /// A sheet opened from an older cached row may believe it can invite on a Docs 6.2.0 subpage
    /// until `load()` re-reads the document; conversely, a row without abilities learns from `load()`.
    func testLoadRefreshesCanCreateAccessesFromTheDocument() async {
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        func detailBody(abilities: String) -> Data {
            Data(
                #"""
                {"id": "11111111-1111-4111-8111-111111111111", "title": "Subpage", "excerpt": null,
                 "abilities": \#(abilities), "computed_link_reach": "restricted", "computed_link_role": null,
                 "created_at": "2026-01-15T10:30:00Z", "creator": null, "depth": 2, "link_role": "reader",
                 "link_reach": "restricted", "numchild": 0, "path": "00010001",
                 "updated_at": "2026-01-15T10:30:00Z", "user_role": "owner"}
                """#.utf8)
        }
        func stub(detailStatus: Int, abilities: String) {
            let body = detailBody(abilities: abilities)
            MockURLProtocol.stubHandler = { request in
                let path = request.url?.path ?? ""
                if path.contains("invitations") {
                    return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
                }
                if path.contains("accesses") {
                    return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
                }
                return .init(statusCode: detailStatus, headers: [:], body: body, error: nil)
            }
        }

        // Opened from a pre-6.2 cached row (canCreateAccesses=true) on a Docs 6.2 subpage: hides invite.
        let subpageVM = makeViewModel(canCreateAccesses: true)
        subpageVM.searchQuery = "alice"
        stub(detailStatus: 200, abilities: #"{"accesses_manage": true, "accesses_create": false}"#)
        await subpageVM.load()
        XCTAssertFalse(subpageVM.canCreateAccesses)
        XCTAssertEqual(subpageVM.searchQuery, "", "hiding the field clears any typed search")

        // Docs 6.1.1 omits `accesses_create`: falls back to `accesses_manage=true`.
        let legacyVM = makeViewModel(canCreateAccesses: false)
        stub(detailStatus: 200, abilities: #"{"accesses_manage": true}"#)
        await legacyVM.load()
        XCTAssertTrue(legacyVM.canCreateAccesses)

        // When the document fetch fails, the seeded value stays rather than flipping.
        let failingVM = makeViewModel(canCreateAccesses: true)
        stub(detailStatus: 500, abilities: #"{}"#)
        await failingVM.load()
        XCTAssertTrue(failingVM.canCreateAccesses)
    }

    func testCancelledLoadDoesNotClaimTheMembersFailedToLoad() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.cancelled))
        }

        let load = Task { await viewModel.load() }
        load.cancel()
        await load.value

        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testLoadFailureSetsErrorMessage() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.load()

        XCTAssertEqual(viewModel.errorKey, .share_error_load)
        XCTAssertFalse(viewModel.isLoading)
    }

    /// While the first load is still running the sheet must not claim "Shared with 0 people":
    /// the count is only known once the members have been read.
    func testTheMemberCountIsHiddenWhileTheFirstLoadIsInFlight() async {
        let viewModel = makeViewModel()
        let gate = MockURLProtocol.ResponseGate()
        let accesses = "[]".data(using: .utf8)!
        let invitations = #"{"count": 0, "next": null, "previous": null, "results": []}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { request in
            let body = request.url?.path.contains("invitations") == true ? invitations : accesses
            return .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: gate)
        }

        let load = Task { await viewModel.load() }
        await waitUntil { viewModel.isLoading }

        XCTAssertFalse(viewModel.showsMemberCount)

        gate.open()
        await load.value

        XCTAssertTrue(viewModel.showsMemberCount)
    }

    /// A failed first load has read nothing either: the error shows, not "Shared with 0 people".
    func testTheMemberCountIsHiddenAfterAFailedFirstLoad() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.load()

        XCTAssertEqual(viewModel.errorKey, .share_error_load)
        XCTAssertFalse(viewModel.showsMemberCount)
        XCTAssertFalse(viewModel.showsLoadingPlaceholder)
    }

    func testLoadingPlaceholderShowsOnlyDuringTheFirstLoadAndNeverOnReload() async {
        let viewModel = makeViewModel()
        let firstGate = MockURLProtocol.ResponseGate()
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        MockURLProtocol.stubHandler = { request in
            let body = request.url?.path.contains("invitations") == true ? invitations : accesses
            return .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: firstGate)
        }

        let firstLoad = Task { await viewModel.load() }
        await waitUntil { viewModel.isLoading }
        XCTAssertTrue(viewModel.showsLoadingPlaceholder)

        firstGate.open()
        await firstLoad.value
        XCTAssertFalse(viewModel.showsLoadingPlaceholder)

        // A reload keeps existing members visible instead of replacing them with placeholders.
        let reloadGate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            let body = request.url?.path.contains("invitations") == true ? invitations : accesses
            return .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: reloadGate)
        }
        let reload = Task { await viewModel.load() }
        await waitUntil { viewModel.isLoading }
        XCTAssertFalse(viewModel.showsLoadingPlaceholder)

        reloadGate.open()
        await reload.value
    }

    // MARK: - Mutations: success reloads, failure surfaces a friendly key

    private func routing(
        mutation: @escaping @Sendable (URLRequest) -> MockURLProtocol.Stub, log: RequestRecorder
    ) -> @Sendable (URLRequest) -> MockURLProtocol.Stub {
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        return { request in
            log.record(request)
            if request.httpMethod != "GET" { return mutation(request) }
            if request.url?.path.contains("invitations") == true {
                return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
        }
    }

    func testUpdateRolePatchesTheAccessThenReloadsMembers() async {
        let viewModel = makeViewModel()
        let log = RequestRecorder()
        let accessID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let updated = """
            {"id": "22222222-2222-4222-8222-222222222222", "document": {"id": "11111111-1111-4111-8111-111111111111", "path": "0001", "depth": 1}, "user": null, "team": "", "role": "reader", "abilities": {}, "max_ancestors_role": null, "max_role": "reader"}
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = routing(
            mutation: { _ in .init(statusCode: 200, headers: [:], body: updated, error: nil) }, log: log)

        await viewModel.updateRole(accessID: accessID, role: .reader)

        XCTAssertEqual(log.methods.first, "PATCH")
        XCTAssertEqual(viewModel.members.count, 2, "the member list is reloaded after the change")
        XCTAssertNil(viewModel.errorKey)
    }

    func testUpdateRoleFailureSetsTheUpdateRoleError() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.updateRole(accessID: UUID(), role: .reader)

        XCTAssertEqual(viewModel.errorKey, .share_error_update_role)
    }

    func testATypedAddressNobodyMatchesIsInvitedByEmailWithTheChosenRole() async throws {
        let viewModel = makeViewModel()
        let posted = PostedAccessBody()
        let log = RequestRecorder()
        let accesses = Self.accessesFixture
        let invitations = Self.invitationsFixture
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST" {
                posted.record(request)
                log.record(request)
                let body = """
                    {"id": "77777777-7777-4777-8777-777777777777", "abilities": {}, "created_at": "2026-01-15T10:30:00Z", "email": "nora@example.org", "document": "11111111-1111-4111-8111-111111111111", "role": "editor", "issuer": "33333333-3333-4333-8333-333333333333", "is_expired": false}
                    """.data(using: .utf8)!
                return .init(statusCode: 201, headers: [:], body: body, error: nil)
            }
            if path.contains("invitations") {
                return .init(statusCode: 200, headers: [:], body: invitations, error: nil)
            }
            if path.contains("accesses") {
                return .init(statusCode: 200, headers: [:], body: accesses, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("[]".utf8), error: nil)
        }
        await viewModel.load()
        viewModel.searchQuery = " nora@example.org "
        XCTAssertNil(viewModel.emailToInvite, "not before the search has answered")
        await viewModel.search()
        let email = try XCTUnwrap(viewModel.emailToInvite)
        XCTAssertEqual(email, "nora@example.org")

        await viewModel.invite(.email(email), role: .editor)

        XCTAssertEqual(posted.role, "editor")
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "/invitations/"), 1)
        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertNil(viewModel.errorKey)

        viewModel.searchQuery = "Pending@example.com"
        await viewModel.search()
        XCTAssertNil(viewModel.emailToInvite, "already invited")
    }

    func testOnlySomethingShapedLikeAnAddressIsOfferedAsAnInvitation() {
        XCTAssertEqual(shareInviteEmail(" nora@mail.example.org "), "nora@mail.example.org")
        for text in [
            "nora", "nora@", "nora@example", "@example.org", "no ra@example.org", "a@b@example.org", "a@b..org",
        ] {
            XCTAssertNil(shareInviteEmail(text), text)
        }
    }

    func testRemovingAnInvitationDeletesItViaTheInvitationsPathThenReloads() async {
        let viewModel = makeViewModel()
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = routing(
            mutation: { _ in .init(statusCode: 204, headers: [:], body: Data(), error: nil) }, log: log)
        let invitation = Invitation(
            id: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!, email: "pending@example.com",
            role: .reader, isExpired: false)

        _ = await viewModel.removeMember(.invitation(invitation), currentUserID: nil)

        let invitationPath = "/invitations/44444444-4444-4444-8444-444444444444/"
        XCTAssertEqual(log.count(ofMethod: "DELETE", urlContaining: invitationPath), 1)
        XCTAssertEqual(log.count(ofMethod: "DELETE", urlContaining: "/accesses/"), 0)
        XCTAssertEqual(viewModel.members.count, 2)
        XCTAssertNil(viewModel.errorKey)
    }

    func testRemoveMemberFailureSetsTheRemoveError() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let access = DocumentAccess(id: UUID(), user: nil, team: nil, role: .editor)

        _ = await viewModel.removeMember(.access(access), currentUserID: nil)

        XCTAssertEqual(viewModel.errorKey, .share_error_remove_member)
    }

    func testInviteFailureSetsTheInviteErrorAndKeepsTheSearchState() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let user = UserSearchResult(id: UUID(), email: "new@example.com", fullName: "New", shortName: "New")
        viewModel.searchQuery = "new"
        viewModel.searchResults = [user]

        await viewModel.invite(.user(user), role: .reader)

        XCTAssertEqual(viewModel.errorKey, .share_error_invite)
        XCTAssertEqual(viewModel.searchQuery, "new")
        XCTAssertEqual(viewModel.searchResults, [user])
    }

    func testSuccessfulInviteClearsTheSearchField() async {
        let viewModel = makeViewModel()
        let log = RequestRecorder()
        let created = """
            {"id": "55555555-5555-4555-8555-555555555555", "document": {"id": "11111111-1111-4111-8111-111111111111", "path": "0001", "depth": 1}, "user": null, "team": "", "role": "reader", "abilities": {}, "max_ancestors_role": null, "max_role": "reader"}
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = routing(
            mutation: { _ in .init(statusCode: 201, headers: [:], body: created, error: nil) }, log: log)
        let user = UserSearchResult(id: UUID(), email: "new@example.com", fullName: "New", shortName: "New")
        viewModel.searchQuery = "new"
        viewModel.searchResults = [user]

        await viewModel.invite(.user(user), role: .reader)

        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertTrue(viewModel.searchResults.isEmpty)
    }

    func testUpdateLinkConfigurationFailureKeepsLocalStateAndSetsTheLinkError() async {
        let viewModel = makeViewModel(linkReach: .restricted, linkRole: nil)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.updateLinkConfiguration(reach: .authenticated, role: .reader)

        XCTAssertEqual(viewModel.errorKey, .share_error_update_link)
        XCTAssertEqual(viewModel.linkReach, .restricted)
        XCTAssertNil(viewModel.linkRole)
    }

    // MARK: - User search

    func testSearchInstallsResultsForTheTrimmedQuery() async {
        let viewModel = makeViewModel()
        let body = """
            [{"id": "66666666-6666-4666-8666-666666666666", "email": "cam@example.com", "full_name": "Cam", "short_name": "Cam"}]
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.searchQuery = "  cam "

        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.email), ["cam@example.com"])
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.query, "q=cam&document_id=11111111-1111-4111-8111-111111111111")
    }

    func testSearchFailureSetsTheSearchError() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        viewModel.searchQuery = "cam"

        await viewModel.search()

        XCTAssertEqual(viewModel.errorKey, .share_error_search)
        XCTAssertTrue(viewModel.searchResults.isEmpty)
        XCTAssertFalse(viewModel.showsNoSearchResults)
    }

    func testNoPeopleFoundOnlyShowsAfterAFinishedEmptySearchForTheCurrentQuery() async {
        let viewModel = makeViewModel()
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Data("[]".utf8), error: nil, releasedBy: gate)
        }

        viewModel.searchQuery = "nobody"
        // Typing the first text must not flash "No people found" before the search finishes.
        XCTAssertFalse(viewModel.showsNoSearchResults)

        let search = Task { await viewModel.search() }
        // Still hidden while debouncing and while the request is in flight.
        XCTAssertFalse(viewModel.showsNoSearchResults)
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        XCTAssertFalse(viewModel.showsNoSearchResults)

        gate.open()
        await search.value
        XCTAssertTrue(viewModel.showsNoSearchResults)

        // Changing the text must not reuse the previous query's empty result as its own.
        viewModel.searchQuery = "nob"
        XCTAssertFalse(viewModel.showsNoSearchResults)
    }

    func testASearchFailureClearsPreviousResultsSoOnlyTheErrorShows() async {
        let viewModel = makeViewModel()
        let body = """
            [{"id": "66666666-6666-4666-8666-666666666666", "email": "cam@example.com", "full_name": "Cam", "short_name": "Cam"}]
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.searchQuery = "cam"
        await viewModel.search()
        XCTAssertEqual(viewModel.searchResults.count, 1)

        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        viewModel.searchQuery = "camx"
        await viewModel.search()

        XCTAssertEqual(viewModel.errorKey, .share_error_search)
        XCTAssertTrue(viewModel.searchResults.isEmpty)
        XCTAssertFalse(viewModel.showsNoSearchResults)
    }

    /// An old failure must not outlive the search that replaced it.
    func testASuccessfulSearchClearsAnEarlierSearchError() async {
        let viewModel = makeViewModel()
        viewModel.searchQuery = "cam"
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.search()
        XCTAssertEqual(viewModel.errorKey, .share_error_search)

        let body = """
            [{"id": "66666666-6666-4666-8666-666666666666", "email": "cam@example.com", "full_name": "Cam", "short_name": "Cam"}]
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        await viewModel.search()

        XCTAssertNil(viewModel.errorKey)
    }

    /// The sheet shows one message for every action, and a search runs on every keystroke: typing
    /// must not wipe another action's error.
    func testASearchLeavesAnotherActionsError() async {
        let viewModel = makeViewModel(linkReach: .restricted, linkRole: nil)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.updateLinkConfiguration(reach: .authenticated, role: .reader)
        XCTAssertEqual(viewModel.errorKey, .share_error_update_link)

        viewModel.searchQuery = ""
        await viewModel.search()
        XCTAssertEqual(viewModel.errorKey, .share_error_update_link)
    }

    func testASuccessfulLinkUpdateClearsAnEarlierLinkError() async {
        let viewModel = makeViewModel(linkReach: .restricted, linkRole: nil)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.updateLinkConfiguration(reach: .authenticated, role: .reader)
        XCTAssertEqual(viewModel.errorKey, .share_error_update_link)

        let responseBody = #"{"link_reach": "authenticated", "link_role": "reader"}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: responseBody, error: nil) }
        await viewModel.updateLinkConfiguration(reach: .authenticated, role: .reader)

        XCTAssertNil(viewModel.errorKey)
    }
}

/// Reads the `POST documents/{id}/accesses/` body: who was invited, and as what. Lock-guarded
/// because `MockURLProtocol`'s stub handler runs off the main actor.
final class PostedAccessBody: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: String]] = []

    func record(_ request: URLRequest) {
        guard let body = bodyData(from: request),
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: String]
        else { return }
        lock.lock()
        defer { lock.unlock() }
        bodies.append(json)
    }

    private var last: [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        return bodies.last
    }

    var role: String? { last?["role"] }
    var userID: String? { last?["user_id"] }
}

/// Removing this account's own row in Share: the member list it would reload next is refused, so
/// the sheet must not ask for it — and whether the page survives depends on the link it leaves.
@MainActor
final class ShareViewModelSelfRemovalTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let selfID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let accessID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeViewModel(linkReach: LinkReach) -> ShareViewModel {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        return ShareViewModel(client: client, documentID: documentID, linkReach: linkReach, linkRole: nil)
    }

    /// The signed-in account's own access row.
    private var ownAccess: DocumentAccess {
        DocumentAccess(
            id: accessID,
            user: ShareUser(id: selfID, email: "me@example.com", fullName: "Me", shortName: "Me"),
            team: nil, role: .owner)
    }

    private func stubDeletes(log: RequestRecorder) {
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            if request.httpMethod == "DELETE" {
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            // What the sheet would get if it reloaded: access is gone, so the list is refused.
            return .init(statusCode: 403, headers: [:], body: Data(), error: nil)
        }
    }

    /// Restricted page: the account's only way in was the access row it just removed, so the page
    /// is as good as deleted. Reloading members here would only draw "couldn't load members" over
    /// a page that no longer exists.
    func testRemovingYourOwnAccessDoesNotReloadAndSaysThePageWentWithIt() async {
        let viewModel = makeViewModel(linkReach: .restricted)
        let log = RequestRecorder()
        stubDeletes(log: log)

        let outcome = await viewModel.removeMember(.access(ownAccess), currentUserID: selfID)

        XCTAssertEqual(outcome, .removedSelf(pageIsStillReadable: false))
        XCTAssertEqual(log.count(ofMethod: "GET"), 0, "the members fetch would be refused")
        XCTAssertNil(viewModel.errorKey, "nothing failed — there is just no page left")
        XCTAssertFalse(viewModel.isSaving)
    }

    /// Public (or organisation) reach still reads: only the sheet closes, and the page stays.
    func testRemovingYourOwnAccessOnALinkReadablePageKeepsThePage() async {
        let viewModel = makeViewModel(linkReach: .public)
        let log = RequestRecorder()
        stubDeletes(log: log)

        let outcome = await viewModel.removeMember(.access(ownAccess), currentUserID: selfID)

        XCTAssertEqual(outcome, .removedSelf(pageIsStillReadable: true))
        XCTAssertEqual(log.count(ofMethod: "GET"), 0, "no reload either way")
        XCTAssertNil(viewModel.errorKey)
    }

    /// Anyone else's row is an ordinary removal: the list is reloaded and the sheet stays.
    func testRemovingSomeoneElsesAccessStillReloadsTheMembers() async {
        let viewModel = makeViewModel(linkReach: .restricted)
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            if request.httpMethod == "DELETE" {
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if request.url?.path.contains("invitations") == true {
                return .init(
                    statusCode: 200, headers: [:],
                    body: #"{"count": 0, "next": null, "previous": null, "results": []}"#.data(using: .utf8)!,
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("[]".utf8), error: nil)
        }

        let outcome = await viewModel.removeMember(.access(ownAccess), currentUserID: UUID())

        XCTAssertEqual(outcome, .removed)
        XCTAssertEqual(log.count(ofMethod: "GET"), 3, "accesses, invitations and link access, as after any removal")
    }
}
