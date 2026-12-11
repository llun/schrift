import XCTest

@testable import Schrift

/// The Mac sidebar's compact document rows. CI runs on iOS, so the platform is passed in, as
/// `ControlGeometryTests` does for the Mac control sizes.
final class MacSidebarRowTests: XCTestCase {
    func testOnlyTheMacSidebarUsesTheCompactRow() {
        XCTAssertTrue(macSidebarRowMetrics(mac: true, sidebar: true).isCompact)
        XCTAssertFalse(macSidebarRowMetrics(mac: true, sidebar: false).isCompact, "the Mac page canvas keeps DocRow")
        XCTAssertFalse(macSidebarRowMetrics(mac: false, sidebar: true).isCompact, "the iPad sidebar keeps DocRow")
        XCTAssertFalse(macSidebarRowMetrics(mac: false, sidebar: false).isCompact)
    }

    func testTheCompactRowIs32ptWithAn18To20ptIconAndA16ptDisclosureSlot() {
        let metrics = macSidebarRowMetrics(mac: true, sidebar: true)
        XCTAssertEqual(metrics.height, 32)
        XCTAssertEqual(MacSidebarRowLayout.height, 32)
        XCTAssertTrue((18...20).contains(MacSidebarRowLayout.iconSize))
        XCTAssertEqual(SidebarPageTreeLayout.disclosureWidth, 16, "a leaf keeps the slot so its icon lines up")
    }

    func testTheCompactRowDropsThePagePillThePinBadgeAndTheSecondLine() {
        let compact = macSidebarRowMetrics(mac: true, sidebar: true)
        XCTAssertFalse(compact.showsPageCountPill)
        XCTAssertFalse(compact.showsPinBadge)
        XCTAssertFalse(compact.showsSecondLine)

        for metrics in [
            macSidebarRowMetrics(mac: true, sidebar: false), macSidebarRowMetrics(mac: false, sidebar: true),
        ] {
            XCTAssertTrue(metrics.showsPageCountPill)
            XCTAssertTrue(metrics.showsPinBadge)
            XCTAssertTrue(metrics.showsSecondLine)
            XCTAssertEqual(metrics.height, DocsSpacing.rowMinHeight)
        }
    }

    /// The selected fill must read as a selection on the sidebar, not a 1.06:1 smudge.
    func testTheSelectedFillIsClearlyVisibleOnTheSidebar() {
        XCTAssertGreaterThanOrEqual(contrastRatio(DocsColorHex.brandFillSoft, DocsColorHex.surfaceSunken), 1.2)
        XCTAssertGreaterThanOrEqual(
            contrastRatio(DocsColorHexDark.brandFillSoft, DocsColorHexDark.surfaceSunken), 1.2)
    }

    /// The hairline that separates the sidebar from the page.
    func testTheSidebarHairlineIsVisibleAgainstThePage() {
        XCTAssertGreaterThanOrEqual(contrastRatio(DocsColorHex.borderDefault, DocsColorHex.surfacePage), 1.2)
        XCTAssertGreaterThanOrEqual(
            contrastRatio(DocsColorHexDark.borderDefault, DocsColorHexDark.surfacePage), 1.2)
    }
}
