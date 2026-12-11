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
        XCTAssertEqual(EditorDocumentHeaderMetrics.metadataRowMinHeight(mac: true), 32)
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
        XCTAssertEqual(EditorHeaderTitle("🚀 Release checklist").field, "Release checklist")
        XCTAssertEqual(EditorHeaderTitle("🚀 Release checklist").emoji, "🚀")
        XCTAssertNil(EditorHeaderTitle("Release checklist").emoji)
        XCTAssertEqual(EditorHeaderTitle("Release checklist").field, "Release checklist")
    }

    func testAnEmojiOnlyTitleKeepsItsIconAndAnEmptyField() {
        let split = EditorHeaderTitle("🚀")
        XCTAssertEqual(split.emoji, "🚀")
        XCTAssertEqual(split.field, "")
        XCTAssertEqual(split.stored(fieldText: "Notes"), "🚀 Notes", "text after an icon-only title gets one space")
    }

    func testEmptyingTheFieldKeepsTheIcon() {
        XCTAssertEqual(EditorHeaderTitle("🚀 Foo").stored(fieldText: ""), "🚀")
        XCTAssertEqual(EditorHeaderTitle("🚀").field, "", "and the next render still shows the icon")
    }

    func testAFieldEditKeepsTheOriginalSeparator() {
        XCTAssertEqual(EditorHeaderTitle("🚀Foo").stored(fieldText: "Foo bar"), "🚀Foo bar")
        XCTAssertEqual(EditorHeaderTitle("🚀   Foo").stored(fieldText: "Foo bar"), "🚀   Foo bar")
        XCTAssertEqual(EditorHeaderTitle("🚀 Foo").stored(fieldText: "Foo bar"), "🚀 Foo bar")
    }

    func testATitleWithoutAnEmojiIsSavedAsTyped() {
        XCTAssertEqual(EditorHeaderTitle("Notes").stored(fieldText: " Notes 2 "), " Notes 2 ")
    }

    func testTypingASpaceAtTheEndOfTheFieldSurvivesTheRoundTrip() {
        let stored = EditorHeaderTitle("🚀 Release").stored(fieldText: "Release ")
        XCTAssertEqual(stored, "🚀 Release ")
        XCTAssertEqual(EditorHeaderTitle(stored).field, "Release ")
    }
}
