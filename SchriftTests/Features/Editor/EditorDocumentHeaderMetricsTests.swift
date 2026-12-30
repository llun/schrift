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

    func testTheFieldHoldsAnEmojiTypedSinceTheLastDrawing() {
        let split = EditorDocumentHeaderMetrics.splitTitle
        XCTAssertNil(split("", "🚀 Plan", true), "or the next key would store the emoji twice")
        XCTAssertEqual(split("🚀 Pl", "🚀 Plan", true)?.field, "Plan")
        XCTAssertNil(split("🚀 Pl", "🚀 Plan", false))
    }

    func testReturnInTheTitleLeavesItAndAPastedLineBreakIsASpace() {
        XCTAssertNil(titleFieldText(typed: "Notes\n", over: "Notes"))
        XCTAssertNil(titleFieldText(typed: "No\ntes", over: "Notes"))
        XCTAssertNil(titleFieldText(typed: "\n", over: "Untitled"), "Return over a selected title keeps it")
        XCTAssertNil(titleFieldText(typed: "\n", over: ""))
        XCTAssertNil(titleFieldText(typed: "One\nTwo\n", over: "One\nTwo"), "a title with a line break of its own")
        XCTAssertEqual(titleFieldText(typed: "One\n", over: "One\nTwo"), "One\n", "deleting a word is not Return")
        XCTAssertEqual(titleFieldText(typed: "One\nTwo", over: ""), "One Two")
        XCTAssertEqual(titleFieldText(typed: "Notes 2", over: "Notes"), "Notes 2")
    }

    /// The on-screen keyboard's Return reaches the field itself: no line break may stay behind in it.
    @MainActor
    func testReturnLeavesNoLineBreakInTheField() async throws {
        var edits: [String] = []
        var returns = 0
        let (input, window) = try makeTitleField(
            onEditTitle: { edits.append($0) }, currentTitle: nil,
            onTitleReturn: {
                returns += 1
                return false
            })
        defer { window.isHidden = true }

        input.insertText("\n")
        await waitUntil { returns > 0 }
        // The field takes its text back at its next update, which a busy machine can delay.
        await waitUntil { self.text(of: input) == "Notes" }
        XCTAssertEqual(Set(edits).subtracting(["Notes"]), [], "nor in the title")
    }

    /// The header here is never drawn again, so every key is one that comes between two drawings.
    @MainActor
    func testKeysBetweenTwoDrawingsAreKeptWhenReturnFollows() async throws {
        var title = "Notes"
        var returns = 0
        let (input, window) = try makeTitleField(
            onEditTitle: { title = $0 }, currentTitle: { title },
            onTitleReturn: {
                returns += 1
                return false
            })
        defer { window.isHidden = true }

        for key in [" ", "a", "b", "c", "\n"] { input.insertText(key) }

        await waitUntil { returns > 0 }
        await waitUntil { self.text(of: input) == "Notes abc" }
        XCTAssertEqual(title, "Notes abc")
    }

    /// The title field of a header titled "Notes", with the caret at its end.
    @MainActor
    private func makeTitleField(
        onEditTitle: @escaping (String) -> Void, currentTitle: (() -> String)?, onTitleReturn: @escaping () -> Bool
    ) throws -> (UIView & UITextInput, UIWindow) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let header = EditorDocumentHeader(
            title: "Notes", onEditTitle: onEditTitle, currentTitle: currentTitle, reach: .restricted, peers: [],
            onTitleReturn: onTitleReturn
        ) { EmptyView() }
        let host = UIHostingController(rootView: header.environment(LocalizationStore(userDefaults: defaults)))
        let window = try makeTestWindow()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        func field(in view: UIView) -> (UIView & UITextInput)? {
            if let text = view as? UIView & UITextInput { return text }
            return view.subviews.lazy.compactMap(field(in:)).first
        }
        let input = try XCTUnwrap(field(in: host.view))
        XCTAssertTrue(input.becomeFirstResponder())
        input.selectedTextRange = input.textRange(from: input.endOfDocument, to: input.endOfDocument)
        return (input, window)
    }

    @MainActor
    private func text(of input: UIView & UITextInput) -> String? {
        input.textRange(from: input.beginningOfDocument, to: input.endOfDocument).flatMap(input.text(in:))
    }
}
