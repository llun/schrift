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

    /// The selected fill must read as a selection on every theme's sidebar. `brandFillSubtle` is
    /// exactly Mist's and Paper's `surfaceSunken` — the sidebar's own colour — so the fill is its
    /// own token, and it also has to stay distinguishable from the pointer hover's `surfaceMuted`.
    func testTheSidebarSelectionIsVisibleOnEveryTheme() {
        for theme in AppTheme.allCases {
            for isDark in [false, true] {
                let palette = DocsPalette(theme: theme, isDark: isDark)
                let themeName = "\(theme) \(isDark ? "dark" : "light")"
                XCTAssertGreaterThanOrEqual(
                    contrastRatio(palette.sidebarSelection, palette.surfaceSunken), 1.2,
                    "\(themeName) selection on the sidebar")
                XCTAssertNotEqual(palette.sidebarSelection, palette.surfaceSunken, "\(themeName) invisible selection")
                XCTAssertNotEqual(
                    palette.sidebarSelection, palette.surfaceMuted, "\(themeName) selection and hover differ")
            }
        }
    }

    /// Search matches and the formatting bar's active buttons: seen on the page, and still readable.
    func testTheAccentTintIsVisibleAndReadableOnMistAndPaper() {
        for theme in [AppTheme.mist, .paper] {
            for isDark in [false, true] {
                let palette = DocsPalette(theme: theme, isDark: isDark)
                let name = "\(theme) \(isDark ? "dark" : "light")"
                XCTAssertGreaterThanOrEqual(contrastRatio(palette.accentTint, palette.surfacePage), 1.17, name)
                XCTAssertGreaterThanOrEqual(contrastRatio(palette.textBrand, palette.accentTint), 4.5, name)
                XCTAssertGreaterThanOrEqual(contrastRatio(palette.textPrimary, palette.accentTint), 7, name)
                XCTAssertGreaterThanOrEqual(contrastRatio(palette.textSecondary, palette.accentTint), 4, name)
            }
        }
    }

    /// Profile's title heads its column only where the column is narrower than the screen.
    func testProfileTitlesItsColumnOnAWideIPadOnly() {
        XCTAssertTrue(profileTitlesColumn(isMac: false, sizeClass: .regular))
        XCTAssertFalse(profileTitlesColumn(isMac: false, sizeClass: .compact))
        XCTAssertFalse(profileTitlesColumn(isMac: true, sizeClass: .regular))
    }

    /// The hairline that separates the sidebar from the page.
    func testTheSidebarHairlineIsVisibleAgainstThePage() {
        XCTAssertGreaterThanOrEqual(contrastRatio(DocsColorHex.borderDefault, DocsColorHex.surfacePage), 1.2)
        XCTAssertGreaterThanOrEqual(
            contrastRatio(DocsColorHexDark.borderDefault, DocsColorHexDark.surfacePage), 1.2)
    }
}
