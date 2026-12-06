import XCTest

@testable import Schrift
@testable import SchriftCore

final class FlowLayoutTests: XCTestCase {
    func testAChipWiderThanTheRowIsClippedToIt() {
        XCTAssertEqual(
            flowLayoutItemSize(CGSize(width: 500, height: 30), maxWidth: 320), CGSize(width: 320, height: 30))
    }

    func testChipsWrapToANewRowWhenTheNextWouldNotFit() {
        let size = flowLayoutSize(
            sizes: [CGSize(width: 200, height: 30), CGSize(width: 200, height: 30)],
            maxWidth: 320, spacing: 8)

        XCTAssertEqual(size, CGSize(width: 320, height: 68))
    }

    func testAShortChipKeepsItsIntrinsicWidth() {
        XCTAssertEqual(
            flowLayoutItemSize(CGSize(width: 120, height: 30), maxWidth: 320), CGSize(width: 120, height: 30))
    }
}
