import XCTest

@testable import Schrift
@testable import SchriftCore

/// The link sheet's Save button and its Return key are the same rule: an address was entered.
final class LinkEditorSheetRuleTests: XCTestCase {
    func testSaveAndReturnActOnlyWithAnAddress() {
        XCTAssertFalse(linkEditorCanSave(url: ""), "an empty address saves nothing")
        XCTAssertFalse(linkEditorCanSave(url: "   "), "whitespace is not an address")
        XCTAssertFalse(linkEditorCanSave(url: "\n\t "), "nor is a line break and a tab")
        XCTAssertTrue(linkEditorCanSave(url: "example.com/page"))
        XCTAssertTrue(linkEditorCanSave(url: " example.com "), "surrounding spaces are trimmed, not rejected")
    }
}
