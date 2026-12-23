import XCTest

@testable import Schrift
@testable import SchriftCore

final class SearchSkeletonTests: XCTestCase {
    func testSkeletonShowsWhileSearchingWithNothingToShow() {
        XCTAssertTrue(searchShowsSkeleton(isSearching: true, hasResults: false))
    }

    func testPreviousResultsStayWhileRefining() {
        XCTAssertFalse(searchShowsSkeleton(isSearching: true, hasResults: true))
    }

    func testNoSkeletonWhenIdle() {
        XCTAssertFalse(searchShowsSkeleton(isSearching: false, hasResults: false))
        XCTAssertFalse(searchShowsSkeleton(isSearching: false, hasResults: true))
    }

    /// A search that matched nothing reads the same on the Search screen and in the sidebar's
    /// inline field, because both take the wording from `searchEmptyWording` — the sidebar used to
    /// borrow the empty list's wording for it.
    @MainActor
    func testNoMatchesReadsTheSameWordingOnEveryScreenThatSearches() {
        let suiteName = "SearchSkeletonTests.\(UUID().uuidString)"
        let loc = LocalizationStore(userDefaults: UserDefaults(suiteName: suiteName)!)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let wording = searchEmptyWording(query: "Roadmap", loc: loc)

        XCTAssertEqual(wording.title, loc[.search_empty_title])
        XCTAssertEqual(wording.body, loc.format(.search_empty_body, "Roadmap"), "the query is named")
        XCTAssertNotEqual(wording.title, loc[.home_empty_title], "not the empty list's wording")
    }
}
