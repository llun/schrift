import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

/// The document header's Mac layout, pinned through the platform argument —
/// CI runs on iOS, so the Mac values are asserted here rather than measured.
final class EditorDocumentHeaderMetricsTests: XCTestCase {
    func testTheMacHeaderOpensWithEditorialAirAndThePhoneKeepsItsInset() {
        XCTAssertEqual(EditorDocumentHeaderMetrics.topPadding(mac: true), DocsSpacing.space2XL)
        XCTAssertTrue(
            (40...48).contains(EditorDocumentHeaderMetrics.topPadding(mac: true)),
            "the Mac header starts 40–48pt under the title bar")
        XCTAssertEqual(EditorDocumentHeaderMetrics.topPadding(mac: false), DocsSpacing.spaceSM)
    }

    func testTheMacMetadataRowFloorsAtTheControlHeightAndThePhoneKeepsTheTouchFloor() {
        XCTAssertEqual(
            EditorDocumentHeaderMetrics.metadataRowMinHeight(mac: true),
            DocsSpacing.controlHeight(mac: true))
        XCTAssertEqual(EditorDocumentHeaderMetrics.metadataRowMinHeight(mac: true), 28)
        XCTAssertEqual(
            EditorDocumentHeaderMetrics.metadataRowMinHeight(mac: false), DocsSpacing.rowMinHeight)
    }

    func testTheMacHeaderToBodyGapIs32AndThePhoneKeeps24() {
        XCTAssertEqual(EditorDocumentHeaderMetrics.headerToBodySpacing(mac: true), DocsSpacing.spaceLG)
        XCTAssertEqual(EditorDocumentHeaderMetrics.headerToBodySpacing(mac: false), DocsSpacing.spaceMD)
    }

    func testOnlyTheMacDrawsThePageIconAboveTheTitle() {
        XCTAssertTrue(EditorDocumentHeaderMetrics.drawsPageIconAboveTitle(mac: true))
        XCTAssertFalse(EditorDocumentHeaderMetrics.drawsPageIconAboveTitle(mac: false))
        XCTAssertTrue(
            (44...48).contains(EditorDocumentHeaderMetrics.pageIconSize),
            "the page icon is about 44–48pt")
    }

    func testTheFieldEditsTheTitleWithoutItsPageIconEmoji() {
        XCTAssertEqual(editorHeaderFieldTitle("🚀 Release checklist"), "Release checklist")
        XCTAssertEqual(editorHeaderFieldTitle("Release checklist"), "Release checklist")
        XCTAssertEqual(editorHeaderFieldTitle("🚀"), "🚀", "an emoji-only title is left whole")
    }

    func testAFieldEditRejoinsThePageIconEmoji() {
        XCTAssertEqual(
            editorHeaderStoredTitle(fieldText: "Release checklist", emoji: "🚀"), "🚀 Release checklist")
        XCTAssertEqual(editorHeaderStoredTitle(fieldText: "", emoji: "🚀"), "🚀")
        XCTAssertEqual(editorHeaderStoredTitle(fieldText: "Notes", emoji: nil), "Notes")
    }

    func testTypingASpaceAtTheEndOfTheFieldSurvivesTheRoundTrip() {
        let stored = editorHeaderStoredTitle(fieldText: "Release ", emoji: "🚀")
        XCTAssertEqual(stored, "🚀 Release ")
        XCTAssertEqual(editorHeaderFieldTitle(stored), "Release ")
    }
}
