import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class HomeViewModelSignedInUserTests: HomeViewModelTestCase {
    /// This runs at launch and after re-authentication, and it is the only `/users/me/` a user
    /// who never opens Profile while online ever makes. Without the write-through, their first
    /// offline visit to Profile would still have nothing to show — the bug, moved rather than
    /// fixed. The response is already in hand, so the cache costs no extra request.
    func testRefreshingTheSignedInUserCachesTheProfileForOfflineDisplay() async {
        let suiteName = "HomeViewModelTests.profileCache.\(UUID().uuidString)"
        coordinatorSuiteNames.append(suiteName)
        let cachedUser = CurrentUserCacheStore(userDefaults: UserDefaults(suiteName: suiteName)!)
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 200, headers: [:],
                body: Data(
                    """
                    {"id":"11111111-1111-4111-8111-111111111111","email":"ada@example.org",
                     "full_name":"Ada Lovelace","short_name":"Ada","language":"en-us"}
                    """.utf8),
                error: nil)
        }
        let signedIn = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(signedInUser: signedIn, cachedUser: cachedUser)

        await viewModel.refreshSignedInUser()

        XCTAssertEqual(cachedUser.user?.email, "ada@example.org")
        XCTAssertEqual(cachedUser.user?.fullName, "Ada Lovelace")
        // The method's other write-through, otherwise untested anywhere: this is the only
        // call to `refreshSignedInUser` in the suite, and the id is what gates whether an
        // offline-created document may be listed or replayed at all.
        XCTAssertEqual(signedIn.userID, UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
    }

    /// A `/users/me/` that names the account outside a sign-in (after an unconfirmed handover was
    /// forgotten at launch) files that account's drafts waiting for a server on this server, or its
    /// own page stays read-only with no reason shown. Another account's are not moved.
    func testRefreshingTheSignedInUserFilesThatAccountsWaitingDrafts() async throws {
        let userID = try XCTUnwrap(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            if (request.url?.path ?? "").contains("users/me") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111","email":"ada@example.org"}"#.utf8),
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }
        let viewModel = makeViewModel(signedInUser: makeSignedInUser(userID: nil))
        let suite = try XCTUnwrap(coordinatorSuiteNames.first { $0.hasPrefix("HomeViewModelTests.coordinator.") })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let mine = UUID()
        let theirs = UUID()
        let someoneElse = UUID()
        // Unbound: saved with no server, as the launch leaves drafts waiting for their account.
        PendingDraftStore(userDefaults: defaults).save(
            PendingDraft(documentID: mine, title: "Doc", markdown: "# Mine", updatedAt: Date(), ownerUserID: userID))
        PendingDraftStore(userDefaults: defaults).save(
            PendingDraft(
                documentID: theirs, title: "Doc", markdown: "# Theirs", updatedAt: Date(), ownerUserID: someoneElse))

        await viewModel.refreshSignedInUser()

        let here = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        XCTAssertEqual(here.draft(for: mine, owner: userID)?.markdown, "# Mine")
        XCTAssertNil(here.draft(for: theirs, owner: someoneElse), "another account's waits for its own")
        XCTAssertEqual(here.allDraftsOfEveryAccount().count, 2, "kept")
    }

    /// Failing closed is right; staying closed is not. `SessionStore.noteSessionCookiesReplaced`
    /// leaves the identity unknown when a login's confirming `/users/me/` fails — and that sheet
    /// often completes unattended, so an ordinary blip reaches it with the *same* account signed
    /// in. The store's only other writers run at launch and after a **successful** re-auth, so
    /// without this the user's own offline-created documents stay listed to nobody, and `+`
    /// keeps refusing to mint another, until they relaunch or happen to open Profile.
    func testAPullToRefreshReAsksWhoIsSignedInWhenNothingKnows() async {
        let log = RequestRecorder()
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            // `contains`, not `hasSuffix`: `URL.path` drops the trailing slash, so matching the
            // endpoint's own `users/me/` spelling never fires.
            let path = request.url?.path ?? ""
            if path.contains("users/me") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111","email":"ada@example.org"}"#.utf8),
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }
        let signedIn = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(signedInUser: signedIn)

        await viewModel.refresh()

        XCTAssertEqual(signedIn.userID, UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "users/me/"), 1)
    }

    /// On a fresh sign-in the first load races `refreshSignedInUser` (`RootView`'s `.task`), so it
    /// can capture no owner and cache both lists unstamped — which the editor's `[[` picker reads
    /// as nobody's, so it offers no Home documents until something else reloads. Learning the id
    /// has to be followed by a load that re-stamps them. Sequenced rather than raced: the load
    /// below *is* the one that captured no owner, and the refresh that arrives afterwards is the
    /// id landing.
    func testALoadStartedBeforeTheIdIsKnownIsRestampedOnceItArrives() async {
        let documentID = "33333333-3333-4333-8333-333333333333"
        let userID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let page = Self.paginatedFixture(id: documentID, title: "Home doc", isFavorite: false)
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if path.contains("users/me") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111","email":"ada@example.org"}"#.utf8),
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: page, error: nil)
        }
        let cache = makeCache()
        let signedIn = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(cache: cache, signedInUser: signedIn)

        await viewModel.load()
        XCTAssertTrue(
            cache.documents(fetchedFor: userID).isEmpty,
            "precondition: a load that ran with no known account stamps nothing")

        await viewModel.refreshSignedInUser()

        XCTAssertEqual(signedIn.userID, userID)
        XCTAssertEqual(
            cache.documents(fetchedFor: userID).map { $0.id.uuidString.lowercased() }.first, documentID,
            "learning the id must be followed by a load, or the picker offers no Home documents")
    }

    /// …and only when the id actually changed: the ordinary launch, where the account is already
    /// remembered, must not pay a list fetch for confirming it.
    func testRefreshingAnAlreadyKnownIdDoesNotLoad() async {
        let log = RequestRecorder()
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let path = request.url?.path ?? ""
            if path.contains("users/me") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111","email":"ada@example.org"}"#.utf8),
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }
        let viewModel = makeViewModel(signedInUser: makeSignedInUser())

        await viewModel.refreshSignedInUser()

        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "users/me/"), 1)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "documents/"), 0)
    }

    /// The passive half: reconnect and foreground both land here, so a session left without an
    /// identity recovers without the user having to know to pull.
    func testAReconnectSyncReAsksWhoIsSignedInWhenNothingKnows() async {
        let log = RequestRecorder()
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let path = request.url?.path ?? ""
            if path.contains("users/me") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111","email":"ada@example.org"}"#.utf8),
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }
        let signedIn = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(signedInUser: signedIn)

        await viewModel.syncPendingDrafts()

        XCTAssertEqual(signedIn.userID, UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
        XCTAssertEqual(
            log.count(ofMethod: "GET", urlContaining: "users/me/"), 1,
            "asked once — the guard has to hold on this path too, not just on pull-to-refresh")
        // Learning the id un-hides this device's local rows, and `SignedInUserStore` is neither
        // `@Observable` nor cached — so without a load nothing would redraw them.
        XCTAssertGreaterThan(
            log.count(ofMethod: "GET", urlContaining: "documents/"), 0,
            "a re-learn must be followed by a load, or the rows stay hidden until something else invalidates")
    }

    /// …and only when it actually learned something. A sync that asks and gets nothing back
    /// must not turn every reconnect into a list fetch.
    func testAReconnectSyncThatLearnsNothingDoesNotLoad() async {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        let viewModel = makeViewModel(signedInUser: makeSignedInUser(userID: nil))

        await viewModel.syncPendingDrafts()

        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "documents/"), 0)
        // …and it did ask. Without this the test cannot tell "asked, learned nothing, so did
        // not load" from "the retry was deleted from this path entirely".
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "users/me/"), 1)
    }

    /// **Work Offline is a strict no-network contract on every read path**, and this retry runs
    /// *ahead* of `load()`, so `load()`'s own early return cannot cover it. Unguarded, a
    /// pull-to-refresh in the mode parks the spinner on a 60s `/users/me/` — carrying session
    /// cookies the user asked not to send — and pays it again on every pull, because the id can
    /// never be learned while the network is refused.
    func testWorkOfflineWithholdsTheIdentityRetry() async {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }
        let suiteName = "HomeViewModelTests.workOfflineIdentity.\(UUID().uuidString)"
        coordinatorSuiteNames.append(suiteName)
        let preferences = UserDefaults(suiteName: suiteName)!
        preferences.set(true, forKey: "schrift.workOffline")
        let signedIn = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(userDefaults: preferences, signedInUser: signedIn)

        await viewModel.refresh()
        await viewModel.syncPendingDrafts()

        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "users/me/"), 0)
        XCTAssertNil(signedIn.userID, "and the identity stays unknown, which is the honest answer offline")
    }

    /// And only while the answer is missing — the retry is for a session whose identity was
    /// dropped, not a `/users/me/` on every pull-to-refresh.
    func testAPullToRefreshDoesNotReAskWhoIsSignedInWhenItAlreadyKnows() async {
        let log = RequestRecorder()
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }
        let known = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let signedIn = makeSignedInUser(userID: known)
        let viewModel = makeViewModel(signedInUser: signedIn)

        await viewModel.refresh()

        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "users/me/"), 0)
        XCTAssertEqual(signedIn.userID, known, "and it must not be disturbed")
    }

    /// Account A's `/users/me/` answer landing after B signed in must not name A as the
    /// session: the replica owner check would then authorize B against A's replica.
    func testAnAnswerFromBeforeTheSessionChangedHandsIsNotRemembered() async {
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 200, headers: [:],
                body: Data(#"{"id":"11111111-1111-4111-8111-111111111111"}"#.utf8), error: nil, releasedBy: gate)
        }
        let signedIn = makeSignedInUser()
        let viewModel = makeViewModel(signedInUser: signedIn)
        let refresh = Task { await viewModel.refreshSignedInUser() }
        await waitUntil { MockURLProtocol.lastRequest != nil }
        // What `SessionStore.signIn(serverURL:userID:)` does for account B meanwhile.
        let accountB = UUID()
        signedIn.clear()
        signedIn.remember(accountB)
        gate.open()
        await refresh.value
        XCTAssertEqual(signedIn.userID, accountB)
    }
}
