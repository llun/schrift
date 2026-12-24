import SwiftUI
import XCTest

@testable import Schrift

final class SplitListVisibilityTests: XCTestCase {
    func testTheListIsShownWhileNoDocumentIsOpenAndIsLeftAloneBetweenDocuments() {
        XCTAssertEqual(splitListVisibility(hadDocument: false, hasDocument: false), .all)
        XCTAssertEqual(splitListVisibility(hadDocument: true, hasDocument: false), .all)
        XCTAssertEqual(splitListVisibility(hadDocument: false, hasDocument: true), .automatic)
        XCTAssertNil(splitListVisibility(hadDocument: true, hasDocument: true))
    }
}
