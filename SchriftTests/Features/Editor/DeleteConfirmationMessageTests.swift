import XCTest

@testable import Schrift

/// The one pure pick both delete-confirmation modifiers make — `DeleteConfirmationAlert` over a
/// list row, `OptionsPresentationsModifier` over the Options view model — so every screen words
/// the question identically.
final class DeleteConfirmationMessageTests: XCTestCase {
    func testANothingExtraDeleteHasNoMessage() {
        XCTAssertNil(deleteConfirmationMessageKey(hasLocalSubpages: false, hasServerSubpages: false))
    }

    func testServerSubpagesSayTheyGoWithIt() {
        XCTAssertEqual(
            deleteConfirmationMessageKey(hasLocalSubpages: false, hasServerSubpages: true),
            .options_delete_confirm_server_subpages)
    }

    func testLocalSubpagesKeepTheirOwnSentence() {
        XCTAssertEqual(
            deleteConfirmationMessageKey(hasLocalSubpages: true, hasServerSubpages: false),
            .options_delete_confirm_subpages)
    }

    func testTheGeneralSentenceWinsWhenBothApply() {
        XCTAssertEqual(
            deleteConfirmationMessageKey(hasLocalSubpages: true, hasServerSubpages: true),
            .options_delete_confirm_server_subpages)
    }
}
