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

    // MARK: - Offline

    private let owner = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    private func document(_ id: Int, title: String) -> Document {
        Document(
            id: UUID(uuidString: "00000000-0000-4000-8000-\(String(format: "%012d", id))")!,
            title: title, excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, isFavorite: false, depth: 1, numchild: 0,
            path: String(format: "%04d", id), createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(1_000 + id)), userRole: nil, creator: nil)
    }

    /// The iPad and Mac sidebar field is not a dead control offline: it matches the documents this
    /// device holds, as the pushed Search screen does, and it asks the server nothing.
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
