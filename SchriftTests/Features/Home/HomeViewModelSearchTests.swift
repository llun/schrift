import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class HomeViewModelSearchTests: HomeViewModelTestCase {
    // `nonisolated`: read from inside the `@Sendable` stub handler, which does not run on the
    // main actor this test class is isolated to.
    private nonisolated static func emptyPageFixture() -> Data {
        #"{"count":0,"next":null,"previous":null,"results":[]}"#.data(using: .utf8)!
    }

    /// The inline field must not claim "No Results" before the server has answered: the empty
    /// state is only true once a search has landed.
    func testASearchInFlightIsNotAnEmptyAnswer() async {
        let viewModel = makeViewModel()
        viewModel.searchQuery = "Q3"
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Self.emptyPageFixture(), error: nil, releasedBy: gate)
        }

        let search = Task { await viewModel.search() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }

        XCTAssertTrue(viewModel.isSearching, "the empty state must wait for the answer")
        XCTAssertTrue(viewModel.searchResults.isEmpty)

        gate.open()
        await search.value

        XCTAssertFalse(viewModel.isSearching)
    }

    /// A search called while offline supersedes the one in flight, whose own reset then no longer
    /// applies: it must end the in-flight state itself.
    func testASearchWhileOfflineEndsTheSearchInFlight() async {
        let viewModel = makeViewModel()
        // Work offline turned on while a search was in flight.
        viewModel.isSearching = true
        preferences.set(true, forKey: "schrift.workOffline")
        XCTAssertTrue(viewModel.availability.isOffline)
        viewModel.searchQuery = ""

        await viewModel.search()

        XCTAssertFalse(viewModel.isSearching)
    }

    /// Three keystrokes in quick succession are one question, so they send one request.
    func testThreeQuickKeystrokesSendOneRequest() async {
        let viewModel = makeViewModel()
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Self.emptyPageFixture(), error: nil)
        }

        viewModel.searchQuery = "Q"
        let first = Task { await viewModel.search() }
        viewModel.searchQuery = "Q3"
        let second = Task { await viewModel.search() }
        viewModel.searchQuery = "Q3 "
        let third = Task { await viewModel.search() }
        await first.value
        await second.value
        await third.value

        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "documents/search"), 1)
    }

    // MARK: - Fixtures

    private let owner = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    private func document(_ id: Int, title: String) -> Document {
        Document(
            id: UUID(uuidString: "00000000-0000-4000-8000-\(String(format: "%012d", id))")!,
            title: title, excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, isFavorite: false, depth: 1, numchild: 0,
            path: String(format: "%04d", id), createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(1_000 + id)), userRole: nil, creator: nil)
    }

    // MARK: - Online

    /// The iPad and Mac sidebar's field answers from this device first, as the pushed Search
    /// screen does: the rows are on screen while the server is still thinking.
    func testTheDevicesMatchesShowBeforeTheServerAnswers() async {
        let cache = makeCache()
        cache.saveRecentDocuments([document(1, title: "Roadmap")], fetchedFor: owner)
        let viewModel = makeViewModel(cache: cache, signedInUser: makeSignedInUser(userID: owner))
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Self.emptyPageFixture(), error: nil, releasedBy: gate)
        }

        viewModel.searchQuery = "road"
        let search = Task { await viewModel.search() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 && !viewModel.searchResults.isEmpty }

        XCTAssertTrue(viewModel.isSearching, "the server has not answered yet")
        XCTAssertEqual(viewModel.searchResults.map(\.title), ["Roadmap"] as [String?])

        gate.open()
        await search.value

        XCTAssertEqual(
            viewModel.searchResults.map(\.title), ["Roadmap"] as [String?],
            "the server answered nothing, so the device's row is still the answer")
    }

    /// The server's rows lead in its order; the matches only this device found follow, since a
    /// server search cannot return them.
    func testTheServersRowsAreMergedWithTheDevices() async {
        let cache = makeCache()
        cache.saveRecentDocuments([document(1, title: "Roadmap local")], fetchedFor: owner)
        let viewModel = makeViewModel(cache: cache, signedInUser: makeSignedInUser(userID: owner))
        let body = Self.paginatedFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "Roadmap server", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        viewModel.searchQuery = "road"
        await viewModel.search()

        XCTAssertEqual(
            viewModel.searchResults.map(\.title), ["Roadmap server", "Roadmap local"] as [String?],
            "the server's order first, then what only the device has")
    }

    /// The re-login sheet keeps this screen and its query, and can be answered by another account.
    func testAnotherAccountSigningInIsNotShownTheLastOnesResults() async {
        let cache = makeCache()
        cache.saveRecentDocuments([document(1, title: "Roadmap local")], fetchedFor: owner)
        let signedIn = makeSignedInUser(userID: owner)
        let viewModel = makeViewModel(cache: cache, signedInUser: signedIn)
        let body = Self.paginatedFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "Roadmap server", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.searchQuery = "road"
        await viewModel.search()
        XCTAssertEqual(viewModel.searchResults.count, 2)

        signedIn.clear()
        signedIn.remember(UUID(uuidString: "99999999-9999-4999-8999-999999999999")!)

        XCTAssertTrue(viewModel.searchResults.isEmpty)
    }

    /// A failed search leaves the last answer's rows held, but they answer another question.
    func testAFailedSearchDoesNotShowTheLastQuerysRows() async {
        let viewModel = makeViewModel(signedInUser: makeSignedInUser(userID: owner))
        let body = Self.paginatedFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "Roadmap", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.searchQuery = "road"
        await viewModel.search()
        XCTAssertEqual(viewModel.searchResults.count, 1)

        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        viewModel.searchQuery = "budget"
        await viewModel.search()

        XCTAssertTrue(viewModel.searchResults.isEmpty)
        XCTAssertEqual(viewModel.errorKey, .home_error_search)
    }

    /// A document created here and still waiting to sync is on no server search, so this is the
    /// only way the field can offer it.
    func testADocumentWaitingToSyncIsFoundWhileOnline() async throws {
        let suite = "HomeViewModelTests.drafts.\(UUID().uuidString)"
        coordinatorSuiteNames.append(suite)
        let draftDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        // The draft store stamps its own account, so it has to know the one the create minted under.
        let signedIn = makeSignedInUser()
        SignedInUserStore(userDefaults: draftDefaults).remember(signedIn.userID)
        let draftStore = PendingDraftStore(
            userDefaults: draftDefaults, serverOrigin: "https://docs.example.org")
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(
            signedInUser: signedIn, docs6Config: true, draftStore: draftStore)
        await viewModel.load()
        let created = await viewModel.createDocument()
        let document = try XCTUnwrap(created)
        draftStore.save(
            PendingDraft(documentID: document.id, title: "Roadmap", markdown: "", updatedAt: Date()))
        preferences.set(false, forKey: "schrift.workOffline")
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Self.emptyPageFixture(), error: nil)
        }

        viewModel.searchQuery = "road"
        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.id), [document.id])
    }

    // MARK: - Offline

    /// The iPad and Mac sidebar field is not a dead control offline: it matches the documents this
    /// device holds, as the pushed Search screen does, and it asks the server nothing.
    func testTheInlineFieldFindsDownloadedPagesWhileOffline() async {
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(cache: makeCache(), signedInUser: makeSignedInUser(userID: owner))
        viewModel.saveCoordinator.contentCache.saveOfflineLibrary(offlineLibrary(root: pagedID(1), child: pagedID(2)))

        viewModel.searchQuery = "downloaded child"
        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.id), [pagedID(2)])
    }

    func testTheInlineFieldSearchesThisDeviceWhileOffline() async {
        let cache = makeCache()
        cache.saveRecentDocuments(
            [document(1, title: "Roadmap"), document(2, title: "Meeting notes")], fetchedFor: owner)
        preferences.set(true, forKey: "schrift.workOffline")
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Self.emptyPageFixture(), error: nil)
        }
        let viewModel = makeViewModel(cache: cache, signedInUser: makeSignedInUser(userID: owner))

        viewModel.searchQuery = "road"
        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.title), ["Roadmap"] as [String?])
        XCTAssertFalse(viewModel.isSearching, "the device's answer is the answer")
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "documents/search"), 0, "no request offline")
    }

    /// Another account's cached rows are not this account's to search: the caches outlive sign-out.
    func testOfflineSearchNeverMatchesAnotherAccountsCachedRows() async {
        let cache = makeCache()
        let someoneElse = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
        cache.saveRecentDocuments([document(1, title: "Roadmap")], fetchedFor: someoneElse)
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(cache: cache, signedInUser: makeSignedInUser(userID: owner))

        viewModel.searchQuery = "road"
        await viewModel.search()

        XCTAssertTrue(viewModel.searchResults.isEmpty)
    }

    /// Clearing the field drops the rows the device found, exactly as it drops the server's.
    func testClearingTheFieldWhileOfflineDropsTheDeviceRows() async {
        let cache = makeCache()
        cache.saveRecentDocuments([document(1, title: "Roadmap")], fetchedFor: owner)
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(cache: cache, signedInUser: makeSignedInUser(userID: owner))
        viewModel.searchQuery = "road"
        await viewModel.search()
        XCTAssertFalse(viewModel.searchResults.isEmpty)

        viewModel.searchQuery = ""
        await viewModel.search()

        XCTAssertTrue(viewModel.searchResults.isEmpty)
        XCTAssertFalse(viewModel.isSearching)
    }
}
