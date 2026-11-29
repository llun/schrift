import XCTest

@testable import Schrift

final class TransformedCaretTests: XCTestCase {
    func testInsertionBeforeCaretShiftsItRightByInsertedLength() {
        // "world" -> "Xworld": a one-unit prepend. A caret at 3 (inside "wor|ld") sits entirely
        // after the insertion point, so it shifts right by the inserted length (1).
        XCTAssertEqual(transformedCaret(old: "world", new: "Xworld", caret: 3), 4)
    }

    func testInsertionAfterCaretLeavesItUnchanged() {
        // "hello" -> "helloX": an append. A caret at 2 (inside "he|llo") sits entirely inside the
        // common prefix, so the trailing insertion never touches it.
        XCTAssertEqual(transformedCaret(old: "hello", new: "helloX", caret: 2), 2)
    }

    func testDeletionBeforeCaretShrinksIt() {
        // "Xworld" -> "world": a one-unit removal from the front. A caret at 4 (inside "Xwor|ld")
        // sits after the deletion, so it shrinks left by the removed length (1).
        XCTAssertEqual(transformedCaret(old: "Xworld", new: "world", caret: 4), 3)
    }

    func testCaretAtZeroWithPrependStaysZero() {
        XCTAssertEqual(transformedCaret(old: "world", new: "Xworld", caret: 0), 0)
    }

    func testCaretAtOldEndWithAppendStaysAtOldEndNotNewEnd() {
        // A caret sitting exactly at the end of the old text is the common-prefix boundary, so a
        // trailing append does not carry it forward into the appended text: it stays at the old
        // length (5), not the new one (6).
        XCTAssertEqual(transformedCaret(old: "hello", new: "helloX", caret: 5), 5)
    }

    func testCaretInsideReplacedMiddleClampsToPrefixEnd() {
        // "the cat sat" -> "the dog sat": common prefix "the " (4 units), common suffix " sat"
        // (4 units). A caret at 5 falls inside the replaced "cat"/"dog" middle, so it clamps to
        // the end of the common prefix (4).
        XCTAssertEqual(transformedCaret(old: "the cat sat", new: "the dog sat", caret: 5), 4)
    }

    func testEmptyOldTextClampsCaretIntoNewText() {
        XCTAssertEqual(transformedCaret(old: "", new: "hello", caret: 0), 0)
    }

    func testEmptyNewTextClampsCaretToZero() {
        XCTAssertEqual(transformedCaret(old: "hello", new: "", caret: 3), 0)
    }

    func testEmojiInsertionBeforeCaretShiftsByTwoUTF16Units() {
        // U+1F600 is a UTF-16 surrogate pair (2 code units). Prepending it before "hi" must shift
        // a caret inside "hi" by 2, not by 1 (a Character/grapheme count would get this wrong).
        XCTAssertEqual(transformedCaret(old: "hi", new: "\u{1F600}hi", caret: 1), 3)
    }

    func testCaretPastNewLengthClampsToNewLength() {
        XCTAssertEqual(transformedCaret(old: "hello", new: "hi", caret: 10), 2)
    }

    func testOldEqualsNewLeavesCaretUnchanged() {
        XCTAssertEqual(transformedCaret(old: "hello", new: "hello", caret: 3), 3)
    }

    func testNegativeCaretClampsToZero() {
        XCTAssertEqual(transformedCaret(old: "hello", new: "hi", caret: -5), 0)
    }

    func testTransformedCaretNeverLandsInsideASurrogatePair() {
        // "😀" and "😁" share their high surrogate, so the common prefix ends mid-emoji.
        XCTAssertEqual(transformedCaret(old: "😀x", new: "😁y", caret: 2), 0)
    }
}
