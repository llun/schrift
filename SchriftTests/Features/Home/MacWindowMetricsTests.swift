import XCTest

@testable import Schrift

/// The Mac window's minimum size, and the sidebar width band it is built from.
final class MacWindowMetricsTests: XCTestCase {
    /// The window cannot be dragged so small that the sidebar's narrowest and the editor's reading
    /// column no longer fit side by side: that is what makes a document unreadable rather than small.
    func testTheMinimumWindowFitsTheNarrowestSidebarBesideTheReadingColumn() {
        XCTAssertEqual(macWindowMinimumSize.width, MacSidebarWidth.minimum + DocsSpacing.readingColumnWidth)
        XCTAssertGreaterThanOrEqual(
            macWindowMinimumSize.width - MacSidebarWidth.minimum, DocsSpacing.readingColumnWidth)
        XCTAssertEqual(macWindowMinimumSize.height, 520, "the Settings sheet's own minimum height")
    }

    func testTheSidebarWidthBandIsOrdered() {
        XCTAssertLessThanOrEqual(MacSidebarWidth.minimum, MacSidebarWidth.ideal)
        XCTAssertLessThanOrEqual(MacSidebarWidth.ideal, MacSidebarWidth.maximum)
    }
}
