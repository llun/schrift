import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class HomeViewModelFreshnessTests: HomeViewModelTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000_000)

    private func stubLists(_ recorder: RequestRecorder) {
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }
    }

    func testPassiveReloadInsideTheWindowSkipsTheFetchButPullToRefreshStillFetches() async {
        let recorder = RequestRecorder()
        stubLists(recorder)
        let viewModel = makeViewModel(now: { [unowned self] in self.clock })

        await viewModel.loadIfStale()
        let afterFirst = recorder.count(ofMethod: "GET", urlContaining: "documents/")
        XCTAssertGreaterThan(afterFirst, 0)

        clock = clock.addingTimeInterval(10)
        await viewModel.loadIfStale()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "documents/"), afterFirst)

        await viewModel.refresh()
        XCTAssertGreaterThan(recorder.count(ofMethod: "GET", urlContaining: "documents/"), afterFirst)
    }

    func testMarkingTheListStaleMakesTheNextPassiveReloadFetchInsideTheWindow() async {
        let recorder = RequestRecorder()
        stubLists(recorder)
        let viewModel = makeViewModel(now: { [unowned self] in self.clock })

        await viewModel.loadIfStale()
        let afterFirst = recorder.count(ofMethod: "GET", urlContaining: "documents/")

        clock = clock.addingTimeInterval(5)
        viewModel.markListStale()
        await viewModel.loadIfStale()
        let afterStale = recorder.count(ofMethod: "GET", urlContaining: "documents/")
        XCTAssertGreaterThan(afterStale, afterFirst)

        // The fetch it triggered is fresh again, so a second passive call is skipped.
        await viewModel.loadIfStale()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "documents/"), afterStale)
    }

    func testPassiveReloadAfterTheWindowFetchesAgain() async {
        let recorder = RequestRecorder()
        stubLists(recorder)
        let viewModel = makeViewModel(now: { [unowned self] in self.clock })

        await viewModel.loadIfStale()
        let afterFirst = recorder.count(ofMethod: "GET", urlContaining: "documents/")

        clock = clock.addingTimeInterval(31)
        await viewModel.loadIfStale()

        XCTAssertGreaterThan(recorder.count(ofMethod: "GET", urlContaining: "documents/"), afterFirst)
    }

    func testConcurrentPassiveReloadsCoalesceIntoOneFetch() async {
        // Baseline: how many list requests one passive load issues on its own.
        let baseline = RequestRecorder()
        stubLists(baseline)
        await makeViewModel(now: { [unowned self] in self.clock }).loadIfStale()
        let oneLoad = baseline.count(ofMethod: "GET", urlContaining: "documents/")
        XCTAssertGreaterThan(oneLoad, 0)
        MockURLProtocol.reset()

        let recorder = RequestRecorder()
        let empty = Self.emptyFixture
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 200, headers: [:], body: empty, error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel(now: { [unowned self] in self.clock })

        async let first: Void = viewModel.loadIfStale()
        async let second: Void = viewModel.loadIfStale()
        // Let the second call reach the in-flight guard before the first response lands.
        for _ in 0..<5 { await Task.yield() }
        gate.open()
        _ = await (first, second)

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "documents/"), oneLoad)
    }

    func testForegroundReturnWithStaleListFetchesPassivelyAndFreshDoesNot() async {
        let recorder = RequestRecorder()
        stubLists(recorder)
        let viewModel = makeViewModel(signedInUser: makeSignedInUser(), now: { [unowned self] in self.clock })

        await viewModel.loadIfStale()
        let afterFirst = recorder.count(ofMethod: "GET", urlContaining: "documents/")
        XCTAssertGreaterThan(afterFirst, 0)

        // Fresh (< 30 s): foreground return does not refetch.
        clock = clock.addingTimeInterval(10)
        await handleForegroundReturn(phase: .active, isSignedIn: { true }, homeViewModel: viewModel)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "documents/"), afterFirst)

        // Stale (> 30 s): foreground return refetches passively (no spinner, existing error kept while in flight).
        clock = clock.addingTimeInterval(25)
        let gate = MockURLProtocol.ResponseGate()
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: empty, error: nil, releasedBy: gate)
        }
        viewModel.errorKey = .home_error_load
        let returning = Task {
            await handleForegroundReturn(phase: .active, isSignedIn: { true }, homeViewModel: viewModel)
        }
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        XCTAssertFalse(viewModel.isLoading, "passive foreground reload must not show a spinner over cached rows")
        XCTAssertEqual(viewModel.errorKey, .home_error_load, "passive reload must not clear a visible error")
        gate.open()
        await returning.value

        XCTAssertGreaterThan(recorder.count(ofMethod: "GET", urlContaining: "documents/"), afterFirst)
        XCTAssertEqual(viewModel.errorKey, .home_error_load)
    }

    func testForegroundReturnSkipsWhenInactiveSignedOutOrOffline() async {
        let recorder = RequestRecorder()
        stubLists(recorder)
        let path = FakeNetworkPath(userDefaults: preferences)
        let viewModel = makeViewModel(
            signedInUser: makeSignedInUser(), availability: path.availability, now: { [unowned self] in self.clock })

        await handleForegroundReturn(phase: .inactive, isSignedIn: { true }, homeViewModel: viewModel)
        await handleForegroundReturn(phase: .background, isSignedIn: { true }, homeViewModel: viewModel)
        await handleForegroundReturn(phase: .active, isSignedIn: { false }, homeViewModel: viewModel)

        preferences.set(true, forKey: "schrift.workOffline")
        path.availability.preferencesChanged()
        await handleForegroundReturn(phase: .active, isSignedIn: { true }, homeViewModel: viewModel)
        preferences.set(false, forKey: "schrift.workOffline")
        path.availability.preferencesChanged()

        path.setSatisfied(false)
        await waitUntil { path.availability.isOffline }
        await handleForegroundReturn(phase: .active, isSignedIn: { true }, homeViewModel: viewModel)

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "documents/"), 0)
    }
}
