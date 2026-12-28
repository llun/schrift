import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

final class DocIdentityTests: XCTestCase {
    // MARK: - Leading emoji

    func testLeadingEmojiIsSplitFromTitle() {
        XCTAssertEqual(
            docTitleParts("🚀 Release checklist"), DocTitleParts(emoji: "🚀", title: "Release checklist"))
    }

    func testLeadingEmojiWithoutSpaceIsSplit() {
        XCTAssertEqual(docTitleParts("📝Notes"), DocTitleParts(emoji: "📝", title: "Notes"))
    }

    func testZWJSequenceAndFlagStayWholeEmoji() {
        XCTAssertEqual(
            docTitleParts("👩‍💻 Standup"), DocTitleParts(emoji: "👩‍💻", title: "Standup"))
        XCTAssertEqual(docTitleParts("🇹🇭 Trip"), DocTitleParts(emoji: "🇹🇭", title: "Trip"))
    }

    func testVariationSelectorAndKeycapEmojiAreRecognised() {
        XCTAssertEqual(docTitleParts("❤️ Love"), DocTitleParts(emoji: "❤️", title: "Love"))
        XCTAssertEqual(docTitleParts("1️⃣ First"), DocTitleParts(emoji: "1️⃣", title: "First"))
    }

    func testDigitsAndPunctuationAreNotEmoji() {
        XCTAssertEqual(docTitleParts("2024 plan"), DocTitleParts(emoji: nil, title: "2024 plan"))
        XCTAssertEqual(docTitleParts("#todo"), DocTitleParts(emoji: nil, title: "#todo"))
        XCTAssertEqual(docTitleParts("*bold*"), DocTitleParts(emoji: nil, title: "*bold*"))
    }

    func testEmojiNotAtTheStartIsKept() {
        XCTAssertEqual(docTitleParts("Trip ✈️ plan"), DocTitleParts(emoji: nil, title: "Trip ✈️ plan"))
    }

    func testEmojiOnlyTitleIsLeftWhole() {
        XCTAssertEqual(docTitleParts("🚀"), DocTitleParts(emoji: nil, title: "🚀"))
        XCTAssertEqual(docTitleParts("🚀  "), DocTitleParts(emoji: nil, title: "🚀  "))
    }

    func testNilAndEmptyTitles() {
        XCTAssertEqual(docTitleParts(nil), DocTitleParts(emoji: nil, title: ""))
        XCTAssertEqual(docTitleParts(""), DocTitleParts(emoji: nil, title: ""))
    }

    // MARK: - Tile tint

    func testTintIsDeterministicForAnId() throws {
        let id = try XCTUnwrap(UUID(uuidString: "E0B8A8B0-1C2D-4F3A-9A7B-0123456789AB"))
        XCTAssertEqual(docTileTintIndex(for: id), docTileTintIndex(for: id))
        XCTAssertEqual(docTileTintIndex(for: id), 5)
        let again = try XCTUnwrap(UUID(uuidString: "e0b8a8b0-1c2d-4f3a-9a7b-0123456789ab"))
        XCTAssertEqual(docTileTintIndex(for: again), docTileTintIndex(for: id))
    }

    func testTintIndexesMatchTheAvatarPalette() throws {
        for (suffix, expected) in [("1", 1), ("2", 2), ("3", 3)] {
            let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-00000000000\(suffix)"))
            XCTAssertEqual(docTileTintIndex(for: id), expected)
            XCTAssertEqual(docTileTint(for: id).light, avatarColorPalette[expected].light)
            XCTAssertEqual(docTileTint(for: id).dark, avatarColorPalette[expected].dark)
        }
    }

    func testTintAlwaysComesFromThePaletteAndSpreads() {
        var seen = Set<Int>()
        for _ in 0..<200 {
            let index = docTileTintIndex(for: UUID())
            XCTAssertTrue((0..<avatarColorPalette.count).contains(index))
            seen.insert(index)
        }
        XCTAssertGreaterThan(seen.count, 4, "random ids should land on most of the palette")
    }

    // MARK: - Row text helpers

    func testExcerptCollapsesWhitespaceAndDropsBlank() {
        XCTAssertEqual(docRowExcerptText("Decided to ship\n\nthe  chips   Friday "), "Decided to ship the chips Friday")
        XCTAssertNil(docRowExcerptText(nil))
        XCTAssertNil(docRowExcerptText(""))
        XCTAssertNil(docRowExcerptText(" \n\t "))
    }

    func testTheSidebarsDetailLineJoinsOnlyWhatThereIs() {
        XCTAssertEqual(docRowSidebarDetail(date: "3d ago", pageCountLabel: "4 pages"), "3d ago · 4 pages")
        XCTAssertEqual(docRowSidebarDetail(date: "3d ago", pageCountLabel: nil), "3d ago")
        XCTAssertEqual(docRowSidebarDetail(date: "", pageCountLabel: "4 pages"), "4 pages")
    }

    func testTitleLineLimit() {
        XCTAssertEqual(docRowTitleLineLimit(hasDetailLine: false, isStacked: false), 1)
        XCTAssertEqual(docRowTitleLineLimit(hasDetailLine: true, isStacked: false), 2)
        XCTAssertEqual(docRowTitleLineLimit(hasDetailLine: true, isStacked: true), 3)
        XCTAssertEqual(docRowTitleLineLimit(hasDetailLine: false, isStacked: true), 3)
    }

    /// The sidebar's column has room for a second line even when the row's own detail is only the
    /// date, so a long title there wraps instead of truncating at one line.
    func testTheSidebarGivesATitleTwoLinesWithOrWithoutADetailLine() {
        XCTAssertEqual(docRowTitleLineLimit(hasDetailLine: false, isStacked: false, inSidebar: true), 2)
        XCTAssertEqual(docRowTitleLineLimit(hasDetailLine: true, isStacked: false, inSidebar: true), 2)
        XCTAssertEqual(
            docRowTitleLineLimit(hasDetailLine: false, isStacked: true, inSidebar: true), 3,
            "an accessibility size keeps the stacked layout's three")
    }

    // MARK: - Accessibility label

    func testAccessibilityLabelPlacesExcerptLast() {
        XCTAssertEqual(
            docRowAccessibilityLabel(
                title: "Trip", excerpt: "Flights booked", reach: .restricted, date: "Thu",
                pageCountLabel: "4 pages", pinned: true, pinnedLabel: "Pinned",
                sharedWithOrganizationLabel: "Shared with organization", publicLabel: "Public"),
            "Trip, Pinned, Thu, 4 pages, Flights booked"
        )
    }

    func testAccessibilityLabelCapsALongExcerpt() {
        // 195 characters. The first 100 hold two whole sentences and the start of a third, so
        // the cut lands on the space after the second sentence's "call." (char 97).
        let sentence = "Decisions and follow-ups from the planning call."
        let excerpt = Array(repeating: sentence, count: 4).joined(separator: " ")
        XCTAssertEqual(
            docRowAccessibilityLabel(
                title: "Trip", excerpt: excerpt, reach: .public, date: "Thu", pinned: false,
                pinnedLabel: "Pinned", sharedWithOrganizationLabel: "Shared with organization",
                publicLabel: "Public"),
            "Trip, Public, Thu, \(sentence) \(sentence)…"
        )
    }

    func testSpokenExcerptReturnsAnExcerptThatFitsUnchanged() {
        XCTAssertEqual(docRowSpokenExcerpt("Flights booked"), "Flights booked")
        let exactlyTheLimit = String(repeating: "a", count: 100)
        XCTAssertEqual(docRowSpokenExcerpt(exactlyTheLimit), exactlyTheLimit)
    }

    func testSpokenExcerptCutsAtTheLastWordBoundaryWithAnEllipsis() {
        // 149 characters. The first 100 are twenty "word " units, so the last space inside the
        // limit is at index 99 and the cut keeps the twenty whole words before it: 99 characters
        // plus the ellipsis.
        let words = Array(repeating: "word", count: 30).joined(separator: " ")
        let expected = Array(repeating: "word", count: 20).joined(separator: " ") + "…"
        XCTAssertEqual(docRowSpokenExcerpt(words), expected)
    }

    func testSpokenExcerptCutsAnUnbrokenRunAtTheLimit() {
        let run = String(repeating: "x", count: 150)
        XCTAssertEqual(docRowSpokenExcerpt(run), String(repeating: "x", count: 100) + "…")
    }

    func testAccessibilityLabelOmitsEmptyExcerptAndPageCount() {
        XCTAssertEqual(
            docRowAccessibilityLabel(
                title: "Trip", excerpt: "", reach: .public, date: "Thu", pageCountLabel: "",
                pinned: false, pinnedLabel: "Pinned",
                sharedWithOrganizationLabel: "Shared with organization", publicLabel: "Public"),
            "Trip, Public, Thu"
        )
    }

    // MARK: - Pinned shelf

    func testPinnedShelfOnlyOnPageCanvasBelowAccessibilitySizes() {
        XCTAssertTrue(pinnedShelfIsEnabled(canvasRole: .page, dynamicTypeSize: .large))
        XCTAssertTrue(pinnedShelfIsEnabled(canvasRole: .page, dynamicTypeSize: .xxxLarge))
        XCTAssertFalse(pinnedShelfIsEnabled(canvasRole: .page, dynamicTypeSize: .accessibility1))
        XCTAssertFalse(pinnedShelfIsEnabled(canvasRole: .sidebar, dynamicTypeSize: .large))
    }
}

@MainActor
final class DocRowPageCountTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "DocRowPageCountTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    func testNoBadgeWithoutSubpages() {
        let store = LocalizationStore(userDefaults: defaults)
        store.language = .english
        XCTAssertNil(docRowPageCountLabel(0, loc: store))
        XCTAssertNil(docRowPageCountLabel(-1, loc: store))
    }

    func testEnglishSingularAndPlural() {
        let store = LocalizationStore(userDefaults: defaults)
        store.language = .english
        XCTAssertEqual(docRowPageCountLabel(1, loc: store), "1 page")
        XCTAssertEqual(docRowPageCountLabel(4, loc: store), "4 pages")
    }

    func testSlovenePluralForms() {
        let store = LocalizationStore(userDefaults: defaults)
        store.language = .slovene
        XCTAssertEqual(docRowPageCountLabel(1, loc: store), "1 stran")
        XCTAssertEqual(docRowPageCountLabel(2, loc: store), "2 strani")
        XCTAssertEqual(docRowPageCountLabel(3, loc: store), "3 strani")
        XCTAssertEqual(docRowPageCountLabel(5, loc: store), "5 strani")
    }
}

/// **A blank title must read as "Untitled document", not as an empty line.** A new document is
/// created with no title, and a whitespace-only one is indistinguishable from it on screen — the
/// `isEmpty` check the four list rows used missed exactly that case.
@MainActor
final class DocRowTitleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "DocRowTitleTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    private func loc(_ language: AppLanguage = .english) -> LocalizationStore {
        let store = LocalizationStore(userDefaults: defaults)
        store.language = language
        return store
    }

    func testAnUntitledDocumentReadsAsTheLocalizedUntitled() {
        let store = loc()

        XCTAssertEqual(docRowTitleParts(nil, loc: store).title, store[.common_untitled])
        XCTAssertEqual(docRowTitleParts("", loc: store).title, store[.common_untitled])
    }

    func testAWhitespaceOnlyTitleReadsAsTheLocalizedUntitled() {
        let store = loc()

        XCTAssertEqual(docRowTitleParts("   ", loc: store).title, store[.common_untitled])
        XCTAssertEqual(docRowTitleParts("\n\t ", loc: store).title, store[.common_untitled])
        // An emoji-only title keeps its emoji: there is something to show, so it is not blank.
        XCTAssertEqual(docRowTitleParts("🚀   ", loc: store).title, "🚀")
    }

    /// The localized wording, not an English constant: the app shows its own Untitled in the
    /// user's language.
    func testTheUntitledWordingFollowsTheChosenLanguage() {
        XCTAssertNotEqual(
            docRowTitleParts(" ", loc: loc(.french)).title,
            docRowTitleParts(" ", loc: loc(.english)).title)
    }

    func testANamedDocumentKeepsItsEmojiSplitAndItsTitle() {
        let store = loc()

        XCTAssertEqual(
            docRowTitleParts("🚀 Release checklist", loc: store), DocTitleParts(emoji: "🚀", title: "Release checklist"))
        XCTAssertEqual(docRowTitleParts("Plan 2026", loc: store), DocTitleParts(emoji: nil, title: "Plan 2026"))
    }
}
