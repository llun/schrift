import XCTest

@testable import Schrift
@testable import SchriftCore

final class WatchListTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let untitled = "Untitled document"

    private func document(title: String?, updatedAt: Date? = nil) -> WatchDocument {
        WatchDocument(id: UUID(), title: title, updatedAt: updatedAt, canEdit: false, markdown: nil)
    }

    private func row(_ document: WatchDocument, locale: Locale = Locale(identifier: "en")) -> (
        emoji: String?, title: String, age: String?
    ) {
        watchRowText(for: document, now: now, locale: locale, untitled: untitled)
    }

    func testLeadingEmojiMovesToTheTile() {
        let text = row(document(title: "🚀 Release checklist"))
        XCTAssertEqual(text.emoji, "🚀")
        XCTAssertEqual(text.title, "Release checklist")
    }

    func testTitleWithoutEmojiKeepsItsTextAndNoTileEmoji() {
        let text = row(document(title: "2024 plan"))
        XCTAssertNil(text.emoji)
        XCTAssertEqual(text.title, "2024 plan")
    }

    func testEmojiOnlyTitleIsKeptWhole() {
        let text = row(document(title: "🚀"))
        XCTAssertNil(text.emoji)
        XCTAssertEqual(text.title, "🚀")
    }

    func testUntitledDocumentUsesTheFallback() {
        let text = row(document(title: nil))
        XCTAssertNil(text.emoji)
        XCTAssertEqual(text.title, untitled)
    }

    func testUnknownUpdateTimeHasNoAge() {
        XCTAssertNil(row(document(title: "Plan", updatedAt: nil)).age)
    }

    func testAgeIsRelativeToNow() {
        let text = row(document(title: "Plan", updatedAt: now.addingTimeInterval(-7200)))
        // The iPhone's shared formatter, so both apps word an age the same way.
        XCTAssertEqual(
            text.age,
            RelativeDateFormatterCache.shared.string(
                for: now.addingTimeInterval(-7200), relativeTo: now, locale: Locale(identifier: "en")))
        XCTAssertTrue(text.age?.contains("ago") == true, "a past time reads as past: \(text.age ?? "nil")")
    }

    func testAgeUsesTheGivenLocale() {
        let document = document(title: "Plan", updatedAt: now.addingTimeInterval(-7200))
        XCTAssertNotEqual(
            row(document, locale: Locale(identifier: "en")).age,
            row(document, locale: Locale(identifier: "fr")).age)
    }
}
