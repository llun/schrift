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
}
