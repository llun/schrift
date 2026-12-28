import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// PR05a: inline marks, links and colours on the native selection. Each
/// action is one durable `.marks` (or typing) command through the engine; a
/// mark-only change patches marks only and never touches the text.
@MainActor
final class NativeFormattingTests: NativeEditingTestCase {
    private let bold = TextMark(key: "bold", valueJSON: "{}")

    // MARK: - Mark-only commands

    func testBoldOverAWordIsOneMarksOnlyCommandAndTogglesOff() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let recorder = PatchLog(session)
        let before = texts(session)
        try select(harness, from: (Self.firstID, 0), to: (Self.firstID, 5))

        let toggled1 = await harness.run { harness.input.toggleMark("bold") }
        XCTAssertTrue(toggled1)
        XCTAssertEqual(
            harness.log.commands.last?.kind,
            .marks(NativeMarkCommand(startOffset: 0, endBlockID: Self.firstID, endOffset: 5, attributes: [bold])))
        XCTAssertEqual(try block(session, Self.firstID).runs.map(\.text), ["First", " paragraph."])
        XCTAssertEqual(try block(session, Self.firstID).runs.first?.marks.map(\.key), ["bold"])
        XCTAssertEqual(harness.view.selectedRange, NSRange(location: 0, length: 5), "the selection is kept")
        XCTAssertEqual(harness.input.activeMarks, [bold])
        assertMarksOnly(recorder, session: session, texts: before)
        try await assertConsistent(harness, localCommands: 1)

        let toggled2 = await harness.run { harness.input.toggleMark("bold") }
        XCTAssertTrue(toggled2)
        XCTAssertEqual(
            harness.log.commands.last?.kind,
            .marks(
                NativeMarkCommand(
                    startOffset: 0, endBlockID: Self.firstID, endOffset: 5,
                    attributes: [TextMark(key: "bold", valueJSON: "null")])))
        XCTAssertEqual(try block(session, Self.firstID).runs.map(\.text), ["First paragraph."])
        XCTAssertEqual(harness.input.activeMarks, [])
        assertMarksOnly(recorder, session: session, texts: before)
        try await assertConsistent(harness, localCommands: 2)
    }

    /// A half-bold selection reads as not bold; Bold turns it all on. Mixed
    /// marks under one new mark still patch marks only, one delta per run.
    func testPartialAndMixedRunsToggleAllOn() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let recorder = PatchLog(session)
        let before = texts(session)
        // "has bold": "has " is plain, "bold" is bold.
        try select(harness, from: (Self.secondID, 17), to: (Self.secondID, 25))
        XCTAssertEqual(harness.input.activeMarks, [], "a partial run is not on")
        let toggledBold = await harness.run { harness.input.toggleMark("bold") }
        XCTAssertTrue(toggledBold)
        XCTAssertEqual(try runs(session, Self.secondID, "bold"), ["has bold words"])
        try await assertConsistent(harness, localCommands: 1)

        // "paragraph has bold": plain, then bold; italic then underline over it.
        try select(harness, from: (Self.secondID, 7), to: (Self.secondID, 11))
        let toggledItalic = await harness.run { harness.input.toggleMark("italic") }
        XCTAssertTrue(toggledItalic)
        try select(harness, from: (Self.secondID, 7), to: (Self.secondID, 25))
        XCTAssertEqual(harness.input.activeMarks, [])
        let toggledUnderline = await harness.run { harness.input.toggleMark("underline") }
        XCTAssertTrue(toggledUnderline)
        let second = try block(session, Self.secondID)
        XCTAssertEqual(
            second.runs.map { "\($0.text)|\($0.marks.map(\.key).sorted().joined(separator: ","))" },
            [
                "Second |", "para|italic,underline", "graph |underline", "has bold|bold,underline",
                " words|bold", " inside it.|",
            ])
        XCTAssertEqual(harness.input.activeMarks.map(\.key), ["underline"])
        assertMarksOnly(recorder, session: session, texts: before)
        try await assertConsistent(harness, localCommands: 3)
    }

    func testFormattingAcrossBlocksIsOneCommand() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let recorder = PatchLog(session)
        let before = texts(session)
        try select(harness, from: (Self.thirdID, 5), to: (Self.firstID, 6))
        let toggledItalic = await harness.run { harness.input.toggleMark("italic") }
        XCTAssertTrue(toggledItalic)
        XCTAssertEqual(
            harness.log.commands.last?.kind,
            .marks(
                NativeMarkCommand(
                    startOffset: 6, endBlockID: Self.thirdID, endOffset: 5,
                    attributes: [TextMark(key: "italic", valueJSON: "{}")])))
        XCTAssertEqual(try runs(session, Self.firstID, "italic"), ["paragraph."])
        XCTAssertEqual(try runs(session, Self.secondID, "italic").joined(), text(of: try block(session, Self.secondID)))
        XCTAssertEqual(try runs(session, Self.thirdID, "italic"), ["Third"])
        XCTAssertEqual(recorder.patches.count, 1, "one transaction")
        assertMarksOnly(recorder, session: session, texts: before)
        try await assertConsistent(harness, localCommands: 1)

        // A whole block with its separator ends at the next block's start:
        // nothing is written there.
        try select(harness, from: (Self.firstID, 0), to: (Self.secondID, 0))
        let toggledStrike = await harness.run { harness.input.toggleMark("strike") }
        XCTAssertTrue(toggledStrike)
        XCTAssertEqual(try runs(session, Self.firstID, "strike").joined(), "First paragraph.")
        XCTAssertEqual(try runs(session, Self.secondID, "strike"), [])
        try await assertConsistent(harness, localCommands: 2)
    }

    func testAnUnsupportedBlockInTheRangeRefusesTheWholeCommand() async throws {
        let harness = try await makeHarness([
            paragraph("a", "Alpha"), BlockNoteBlock(node: "table", props: [], runs: [], id: "t"),
            paragraph("b", "Beta"),
            BlockNoteBlock(
                node: "codeBlock", props: [("language", .string("text"))], runs: [InlineRun("let x")], id: "c"),
        ])
        addTeardownBlock { await harness.close() }
        try select(harness, from: ("a", 2), to: ("b", 2))
        let boldRefused1 = await harness.run { harness.input.toggleMark("bold") }
        XCTAssertFalse(boldRefused1)
        try select(harness, from: ("c", 0), to: ("c", 3))
        let boldRefused2 = await harness.run { harness.input.toggleMark("bold") }
        XCTAssertFalse(boldRefused2)
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        XCTAssertEqual(texts(harness.session).first, "Alpha")
        XCTAssertTrue(harness.session.surface.blocks.allSatisfy { $0.runs.allSatisfy { $0.marks.isEmpty } })
        try await assertConsistent(harness, localCommands: 0)
    }

    /// A caret in a code block takes no mark, colour or link: the controls say so instead of
    /// lighting up for text that is then typed plain.
    func testACaretInACodeBlockTakesNoMarks() async throws {
        let harness = try await makeHarness([
            paragraph("a", "Alpha"),
            BlockNoteBlock(
                node: "codeBlock", props: [("language", .string("text"))], runs: [InlineRun("let x")], id: "c"),
        ])
        addTeardownBlock { await harness.close() }
        try select(harness, from: ("c", 2), to: ("c", 2))
        XCTAssertFalse(harness.input.takesMarks)
        XCTAssertFalse(harness.input.toggleMark("bold"))
        XCTAssertFalse(harness.input.setColor(NativeMark.textColor, name: "red"))
        XCTAssertEqual(harness.input.activeMarks, [])
        XCTAssertNil(harness.input.linkTarget())
        XCTAssertFalse(harness.view.canPerformAction(#selector(NativeTextView.nativeInlineCode), withSender: nil))

        try select(harness, from: ("a", 2), to: ("a", 2))
        XCTAssertTrue(harness.input.takesMarks)
        XCTAssertNotNil(harness.input.linkTarget())
        try select(harness, from: ("a", 2), to: ("c", 2))
        XCTAssertTrue(harness.input.takesMarks, "a selection that is not all code keeps the controls")
    }

    /// A code block selected with its line end reaches the next block's start and none of its text,
    /// and the caret at the document's very end is still in the last block.
    func testTheEdgesOfACodeBlockTakeNoMarks() async throws {
        let code = { (id: String) in
            BlockNoteBlock(
                node: "codeBlock", props: [("language", .string("text"))], runs: [InlineRun("let x")], id: id)
        }
        let harness = try await makeHarness([code("c"), paragraph("a", "Alpha"), code("d")])
        addTeardownBlock { await harness.close() }
        try select(harness, from: ("c", 0), to: ("a", 0))
        XCTAssertFalse(harness.input.takesMarks)
        harness.view.selectedRange = NSRange(location: harness.session.surface.rangeIndex.length, length: 0)
        harness.input.textViewDidChangeSelection(harness.view)
        XCTAssertFalse(harness.input.takesMarks)
    }

    /// A divider or an image has no text to mark: the controls are off there, and the caret at the
    /// document's very end follows the last block.
    func testABlockWithNoTextTakesNoMarks() async throws {
        let harness = try await makeHarness([
            paragraph("a", "Alpha"), BlockNoteBlock(node: "divider", props: [], runs: [], id: "d"),
            BlockNoteBlock(node: "image", props: [("url", .string(""))], runs: [], id: "i"), paragraph("b", "Beta"),
        ])
        addTeardownBlock { await harness.close() }
        for block in ["d", "i"] {
            try select(harness, from: (block, 0), to: (block, 0))
            XCTAssertFalse(harness.input.takesMarks, block)
            XCTAssertFalse(harness.input.toggleMark("bold"), block)
            XCTAssertNil(harness.input.linkTarget(), block)
        }
        try select(harness, from: ("d", 0), to: ("i", 1))
        XCTAssertFalse(harness.input.takesMarks)
        try select(harness, from: ("a", 1), to: ("b", 2))
        XCTAssertTrue(harness.input.takesMarks, "the text around them still takes marks")
        try select(harness, from: ("b", 4), to: ("b", 4))
        XCTAssertTrue(harness.input.takesMarks, "the end of the document is in its last paragraph")
    }

    /// The editor's own jump moves the caret too, in a view that is not the first responder.
    func testAJumpOutOfACodeBlockGivesTheControlsBack() async throws {
        let harness = try await makeHarness([
            BlockNoteBlock(
                node: "codeBlock", props: [("language", .string("text"))], runs: [InlineRun("let x")], id: "c"),
            paragraph("a", "Alpha"),
        ])
        addTeardownBlock { await harness.close() }
        try select(harness, from: ("c", 2), to: ("c", 2))
        XCTAssertFalse(harness.input.takesMarks)
        harness.input.focus(at: "a")
        XCTAssertTrue(harness.input.takesMarks)
    }

    func testColorsAreBlockNoteNamesAndRenderInBothThemes() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try select(harness, from: (Self.thirdID, 0), to: (Self.thirdID, 5))
        let colorRed = await harness.run { harness.input.setColor(NativeMark.textColor, name: "red") }
        XCTAssertTrue(colorRed)
        let colorYellow = await harness.run { harness.input.setColor(NativeMark.backgroundColor, name: "yellow") }
        XCTAssertTrue(colorYellow)
        let third = try block(session, Self.thirdID)
        XCTAssertEqual(
            third.runs.first?.marks.map { "\($0.key)=\($0.valueJSON)" }.sorted(),
            [#"backgroundColor={"stringValue":"yellow"}"#, #"textColor={"stringValue":"red"}"#])
        let location = try location(session, Self.thirdID, 1)
        let foreground = try XCTUnwrap(
            harness.view.textStorage.attribute(.foregroundColor, at: location, effectiveRange: nil) as? UIColor)
        let light = foreground.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let dark = foreground.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        XCTAssertNotEqual(light, UIColor.label.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)))
        XCTAssertNotNil(harness.view.textStorage.attribute(.backgroundColor, at: location, effectiveRange: nil))
        XCTAssertNotEqual(light, dark, "BlockNote's red is lighter on a dark page")
        try await assertConsistent(harness, localCommands: 2)

        let colorCleared = await harness.run { harness.input.setColor(NativeMark.textColor, name: nil) }
        XCTAssertTrue(colorCleared)
        XCTAssertEqual(try block(session, Self.thirdID).runs.first?.marks.map(\.key), ["backgroundColor"])
        try await assertConsistent(harness, localCommands: 3)
    }

    // MARK: - Unknown marks

    func testUnknownMarksRenderAndSurviveEveryEdit() async throws {
        let comment = (key: "comment", valueJSON: #"{"threadId":"t1"}"#)
        let harness = try await makeHarness([
            BlockNoteBlock(
                node: "paragraph", props: Self.paragraphProps,
                runs: [InlineRun("keep "), InlineRun("this", marks: [comment]), InlineRun(" note")], id: "u")
        ])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        XCTAssertTrue(session.canType, "an unknown mark no longer makes the document read-only")
        XCTAssertEqual(texts(session), ["keep this note"])
        func commentRuns() throws -> [String] {
            try block(session, "u").runs.filter { $0.marks.contains { $0.key == "comment" } }.map(\.text)
        }
        XCTAssertEqual(try commentRuns(), ["this"])

        try select(harness, from: ("u", 0), to: ("u", 14))
        let boldToggled = await harness.run { harness.input.toggleMark("bold") }
        XCTAssertTrue(boldToggled)
        XCTAssertEqual(try commentRuns(), ["this"])
        XCTAssertEqual(
            try block(session, "u").runs.first { $0.text == "this" }?.marks.map(\.key).sorted(), ["bold", "comment"])
        try await assertConsistent(harness, localCommands: 1)

        // Typing at its edge does not spread it; typing inside keeps it.
        setSelection(harness, NSRange(location: 9, length: 0))
        let replaced1 = await harness.run { harness.input.replace(range: NSRange(location: 9, length: 0), with: "!") }
        XCTAssertTrue(replaced1)
        setSelection(harness, NSRange(location: 6, length: 0))
        let replaced2 = await harness.run { harness.input.replace(range: NSRange(location: 6, length: 0), with: "i") }
        XCTAssertTrue(replaced2)
        XCTAssertEqual(try commentRuns(), ["tihis"])
        XCTAssertEqual(texts(session), ["keep tihis! note"])
        try await assertConsistent(harness, localCommands: 3)

        // A Return through it keeps both halves marked.
        setSelection(harness, NSRange(location: 7, length: 0))
        let newlineInserted = await harness.run { harness.input.insertNewline() }
        XCTAssertTrue(newlineInserted)
        XCTAssertEqual(
            session.surface.blocks.flatMap { $0.runs.filter { $0.marks.contains { $0.key == "comment" } } }.map(\.text),
            ["ti", "his"])
        try await assertConsistent(harness, localCommands: 4)
    }

    // MARK: - Links

    func testLinkInsertEditRelabelAndRemove() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        func link() throws -> [String] {
            try block(session, Self.firstID).runs.compactMap { run in
                run.marks.first { $0.key == "link" }.flatMap { YBlockProjection.linkHref(from: $0.valueJSON) }
                    .map { "\(run.text)→\($0)" }
            }
        }

        try select(harness, from: (Self.firstID, 0), to: (Self.firstID, 5))
        let new = try XCTUnwrap(harness.input.linkTarget())
        XCTAssertEqual(new.label, "First")
        XCTAssertNil(new.href)
        let badLink = await harness.run { harness.input.applyLink(label: "First", url: "javascript:alert(1)", to: new) }
        XCTAssertFalse(badLink)
        let goodLink1 = await harness.run { harness.input.applyLink(label: "First", url: "example.com/a", to: new) }
        XCTAssertTrue(goodLink1)
        XCTAssertEqual(
            harness.log.commands.last?.kind,
            .marks(
                NativeMarkCommand(
                    startOffset: 0, endBlockID: Self.firstID, endOffset: 5,
                    attributes: [TextMark(key: "link", valueJSON: #"{"href":"https://example.com/a"}"#)])))
        XCTAssertEqual(try link(), ["First→https://example.com/a"])
        try await assertConsistent(harness, localCommands: 1)

        // A caret inside the link edits the whole link.
        setSelection(harness, NSRange(location: 2, length: 0))
        let existing = try XCTUnwrap(harness.input.linkTarget())
        XCTAssertEqual(existing.range, NSRange(location: 0, length: 5))
        XCTAssertEqual(existing.href, "https://example.com/a")
        let goodLink2 = await harness.run {
            harness.input.applyLink(label: "First", url: "https://docs.example.org/", to: existing)
        }
        XCTAssertTrue(goodLink2)
        XCTAssertEqual(try link(), ["First→https://docs.example.org/"])
        try await assertConsistent(harness, localCommands: 2)

        // A new label is typed with the link, as one command.
        let relabel = try XCTUnwrap(harness.input.linkTarget())
        let relabeled = await harness.run {
            harness.input.applyLink(label: "Home", url: "https://docs.example.org/", to: relabel)
        }
        XCTAssertTrue(relabeled)
        XCTAssertEqual(texts(session).first, "Home paragraph.")
        XCTAssertEqual(try link(), ["Home→https://docs.example.org/"])
        try await assertConsistent(harness, localCommands: 3)

        setSelection(harness, NSRange(location: 1, length: 0))
        let toRemove = try XCTUnwrap(harness.input.linkTarget())
        let removed = await harness.run { harness.input.removeLink(toRemove) }
        XCTAssertTrue(removed)
        XCTAssertEqual(try link(), [])
        XCTAssertEqual(texts(session).first, "Home paragraph.")
        try await assertConsistent(harness, localCommands: 4)

        // At a caret with no label, the address is inserted as the link text.
        let end = try location(session, Self.firstID, 15)
        setSelection(harness, NSRange(location: end, length: 0))
        let caret = try XCTUnwrap(harness.input.linkTarget())
        let insertedLink = await harness.run { harness.input.applyLink(label: " ", url: "example.com", to: caret) }
        XCTAssertTrue(insertedLink)
        XCTAssertEqual(try link(), ["https://example.com→https://example.com"])
        try await assertConsistent(harness, localCommands: 5)
    }

    /// The link sheet stays open while a collaborator edits. Its range was read when it opened, so
    /// saving must link the word that is selected now, not whatever moved into its old place.
    func testSavingALinkAfterAPeerEditLinksTheSelectedText() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try select(harness, from: (Self.firstID, 0), to: (Self.firstID, 5))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        let peer = try makeDoc(clientID: 2)
        defer { peer.destroy() }
        try await session.integrateServerState(
            try BlockNoteWriter(doc: peer).replaceText(block: Self.firstID, range: 0..<0, with: "Peer "))
        await harness.settle()

        let saved = await harness.run { harness.input.applyLink(label: "First", url: "example.com/a", to: opened) }
        XCTAssertTrue(saved)
        XCTAssertEqual(texts(session).first, "Peer First paragraph.")
        let linked = try block(session, Self.firstID).runs.filter { $0.marks.contains { $0.key == "link" } }
        XCTAssertEqual(linked.map(\.text), ["First"], "the selected word, not the text now at its old offsets")
    }

    /// The sheet's other paths read the same range: a label typed in the sheet, a new link at a caret,
    /// and Remove link. A collaborator's text in the block above moves all three.
    func testTheSheetsOtherPathsFollowAPeerEditToo() async throws {
        func linkedRuns(_ session: NativeEditorSession) throws -> [String] {
            try block(session, Self.secondID).runs.filter { $0.marks.contains { $0.key == "link" } }.map(\.text)
        }
        func peerTypesAbove(_ harness: Harness) async throws {
            let peer = try makeDoc(clientID: 2)
            defer { peer.destroy() }
            try await harness.session.integrateServerState(
                try BlockNoteWriter(doc: peer).replaceText(block: Self.firstID, range: 0..<0, with: "Peer "))
            await harness.settle()
        }

        let edited = try await makeHarness()
        addTeardownBlock { await edited.close() }
        try select(edited, from: (Self.secondID, 0), to: (Self.secondID, 6))
        let word = try XCTUnwrap(edited.input.linkTarget())
        try await peerTypesAbove(edited)
        let relabelled = await edited.run { edited.input.applyLink(label: "Start", url: "example.com/a", to: word) }
        XCTAssertTrue(relabelled)
        XCTAssertEqual(
            Array(texts(edited.session).prefix(2)),
            [
                "Peer First paragraph.", "Start paragraph has bold words inside it.",
            ])
        XCTAssertEqual(try linkedRuns(edited.session), ["Start"])

        let caret = try await makeHarness()
        addTeardownBlock { await caret.close() }
        setSelection(caret, NSRange(location: try location(caret.session, Self.secondID, 6), length: 0))
        let point = try XCTUnwrap(caret.input.linkTarget())
        XCTAssertEqual(point.range.length, 0)
        try await peerTypesAbove(caret)
        let inserted = await caret.run { caret.input.applyLink(label: "site", url: "example.com/a", to: point) }
        XCTAssertTrue(inserted)
        XCTAssertEqual(texts(caret.session)[1], "Secondsite paragraph has bold words inside it.")
        XCTAssertEqual(try linkedRuns(caret.session), ["site"])

        let removed = try await makeHarness()
        addTeardownBlock { await removed.close() }
        try select(removed, from: (Self.secondID, 0), to: (Self.secondID, 6))
        let plain = try XCTUnwrap(removed.input.linkTarget())
        let linked = await removed.run { removed.input.applyLink(label: "Second", url: "example.com/a", to: plain) }
        XCTAssertTrue(linked)
        let link = try XCTUnwrap(removed.input.linkTarget())
        XCTAssertEqual(link.href, "https://example.com/a")
        try await peerTypesAbove(removed)
        let unlinked = await removed.run { removed.input.removeLink(link) }
        XCTAssertTrue(unlinked)
        XCTAssertEqual(try linkedRuns(removed.session), [], "the whole link, not the letters at its old place")
        XCTAssertEqual(texts(removed.session)[1], "Second paragraph has bold words inside it.")
    }

    /// The selection is only how a moved target is found. While the document has not changed, the
    /// sheet's own range is exact, wherever the selection has gone.
    func testSavingALinkWithoutTheSelectionUsesTheSheetsRange() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try select(harness, from: (Self.firstID, 0), to: (Self.firstID, 5))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        setSelection(harness, NSRange(location: try location(session, Self.secondID, 3), length: 0))

        let saved = await harness.run { harness.input.applyLink(label: "First", url: "example.com/a", to: opened) }
        XCTAssertTrue(saved)
        let linked = try block(session, Self.firstID).runs.filter { $0.marks.contains { $0.key == "link" } }
        XCTAssertEqual(linked.map(\.text), ["First"])
    }

    /// The same when what is selected now is equal text: the sheet opened on the first "the".
    func testSavingALinkKeepsToItsRangeWhenEqualTextIsSelected() async throws {
        let harness = try await makeHarness([paragraph("p1", "the the")])
        addTeardownBlock { await harness.close() }
        try select(harness, from: ("p1", 0), to: ("p1", 3))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        try select(harness, from: ("p1", 4), to: ("p1", 7))

        let saved = await harness.run { harness.input.applyLink(label: "the", url: "example.com/a", to: opened) }
        XCTAssertTrue(saved)
        let runs = try block(harness.session, "p1").runs
        XCTAssertEqual(runs.map(\.text), ["the", " the"])
        XCTAssertEqual(runs.map { $0.marks.contains { $0.key == "link" } }, [true, false])
    }

    /// Once the document has changed, the selection is the only way to find where the text went.
    /// With the selection elsewhere, Save refuses instead of trusting offsets from before, even when
    /// the edit was below and they happen to be right.
    func testSavingALinkAfterAPeerEditWithoutTheSelectionIsRefused() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try select(harness, from: (Self.secondID, 0), to: (Self.secondID, 6))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        setSelection(harness, NSRange(location: try location(session, Self.thirdID, 3), length: 0))
        let peer = try makeDoc(clientID: 2)
        defer { peer.destroy() }
        try await session.integrateServerState(
            try BlockNoteWriter(doc: peer).replaceText(block: Self.thirdID, range: 0..<0, with: "Peer "))
        await harness.settle()

        let closed = await harness.run { harness.input.applyLink(label: "Second", url: "example.com/a", to: opened) }
        XCTAssertTrue(closed)
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        XCTAssertEqual(harness.log.commands.count, 0, "nothing was written")
    }

    /// Text can move with no new revision: a key shown before its answer, or one rolled back. The
    /// sheet's range is only exact while it still reads what the sheet opened on.
    func testSavingALinkChecksItsRangeStillReadsTheSameAtTheSameRevision() async throws {
        let gate = Latch(open: true)
        let harness = try await makeHarness(hooks: .init(beforeMessage: { _ in await gate.passing() }))
        addTeardownBlock {
            gate.open()
            await harness.close()
        }
        let session = harness.session
        try select(harness, from: (Self.secondID, 0), to: (Self.secondID, 6))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        gate.close()
        let caret = NSRange(location: try location(session, Self.firstID, 3), length: 0)
        setSelection(harness, caret)
        XCTAssertTrue(harness.input.replace(range: caret, with: "x"))
        XCTAssertEqual(texts(session).first, "Firxst paragraph.", "shown before its answer")

        XCTAssertTrue(harness.input.applyLink(label: "Second", url: "example.com/a", to: opened))
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        gate.open()
        await harness.settle()
        XCTAssertEqual(harness.log.commands.count, 1, "only the typed key was written")
        XCTAssertFalse(try block(session, Self.secondID).runs.contains { $0.marks.contains { $0.key == "link" } })
    }

    /// A new link at a caret has no text to follow. When a collaborator deleted the block the caret was
    /// in, the caret is in another block now, and nothing is inserted there.
    func testSavingANewLinkAfterAPeerDeletedItsBlockIsRefused() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        setSelection(harness, NSRange(location: try location(session, Self.secondID, 6), length: 0))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        let peer = try makeDoc(clientID: 2)
        defer { peer.destroy() }
        let writer = BlockNoteWriter(doc: peer)
        try await session.integrateServerState(
            try writer.deleteBlock(try writer.find(Self.secondID).item, id: Self.secondID))
        await harness.settle()
        XCTAssertEqual(texts(session), ["First paragraph.", "Third paragraph."])

        let closed = await harness.run { harness.input.applyLink(label: "site", url: "example.com/a", to: opened) }
        XCTAssertTrue(closed)
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        XCTAssertEqual(texts(session), ["First paragraph.", "Third paragraph."])
        XCTAssertEqual(harness.log.commands.count, 0, "nothing was written")
    }

    /// A caret has no text to check, only its block. When text before it went away with no new
    /// revision and its old offset now lies in the next block, nothing is inserted there.
    func testSavingANewLinkChecksItsCaretIsStillInItsBlockAtTheSameRevision() async throws {
        let gate = Latch(open: true)
        let harness = try await makeHarness(hooks: .init(beforeMessage: { _ in await gate.passing() }))
        addTeardownBlock {
            gate.open()
            await harness.close()
        }
        let session = harness.session
        let end = NSRange(location: try location(session, Self.firstID, 16), length: 0)
        setSelection(harness, end)
        let opened = try XCTUnwrap(harness.input.linkTarget())
        gate.close()
        XCTAssertTrue(harness.input.replace(range: NSRange(location: end.location - 1, length: 1), with: ""))
        XCTAssertEqual(texts(session).first, "First paragraph", "shown before its answer")
        // The caret stays at its old offset, which is now the start of the next block.
        setSelection(harness, end)

        XCTAssertTrue(harness.input.applyLink(label: "site", url: "example.com/a", to: opened))
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        gate.open()
        await harness.settle()
        XCTAssertEqual(harness.log.commands.count, 1, "only the deletion was written")
        XCTAssertEqual(texts(session)[1], "Second paragraph has bold words inside it.")
    }

    /// A collaborator rewrote the very text the sheet opened on: saving changes nothing and says so.
    func testSavingALinkOverTextAPeerRewroteIsRefused() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try select(harness, from: (Self.firstID, 0), to: (Self.firstID, 5))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        let peer = try makeDoc(clientID: 2)
        defer { peer.destroy() }
        try await session.integrateServerState(
            try BlockNoteWriter(doc: peer).replaceText(block: Self.firstID, range: 0..<5, with: "Other"))
        await harness.settle()

        let closed = await harness.run { harness.input.applyLink(label: "First", url: "example.com/a", to: opened) }
        XCTAssertTrue(closed, "the sheet closes")
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        XCTAssertEqual(texts(session).first, "Other paragraph.")
        XCTAssertFalse(try block(session, Self.firstID).runs.contains { $0.marks.contains { $0.key == "link" } })
        XCTAssertEqual(harness.log.commands.count, 0, "nothing was written")
    }

    /// Equal text at the sheet's old offsets is not the text it opened on: the second "the" was
    /// rewritten, and what moved into its place is the first one.
    func testSavingALinkDoesNotTakeEqualTextThatMovedIntoItsPlace() async throws {
        let blocks = [paragraph("p1", "the the")]
        let harness = try await makeHarness(blocks)
        addTeardownBlock { await harness.close() }
        try select(harness, from: ("p1", 4), to: ("p1", 7))
        let opened = try XCTUnwrap(harness.input.linkTarget())
        let peer = try makeDoc(blocks, clientID: 2)
        defer { peer.destroy() }
        let writer = BlockNoteWriter(doc: peer)
        try await harness.session.integrateServerState(try writer.replaceText(block: "p1", range: 4..<7, with: "a"))
        try await harness.session.integrateServerState(try writer.replaceText(block: "p1", range: 0..<0, with: "zzzz"))
        await harness.settle()
        XCTAssertEqual(texts(harness.session), ["zzzzthe a"])

        let closed = await harness.run { harness.input.applyLink(label: "the", url: "example.com/a", to: opened) }
        XCTAssertTrue(closed)
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        XCTAssertFalse(try block(harness.session, "p1").runs.contains { $0.marks.contains { $0.key == "link" } })
        XCTAssertEqual(harness.log.commands.count, 0, "nothing was written")
    }

    // MARK: - Typing

    func testTypingContinuesTheMarksAtTheCaret() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        // The end of "bold words": typing stays bold, and Yjs inherits it, so
        // the command carries no explicit marks.
        let r1 = try range(session, Self.secondID, 31)
        setSelection(harness, r1)
        XCTAssertEqual(harness.input.activeMarks, [bold])
        let font = try XCTUnwrap(harness.view.typingAttributes[.font] as? UIFont)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitBold), "typing attributes follow the caret")
        let typedX = await harness.run { harness.input.replace(range: r1, with: "X") }
        XCTAssertTrue(typedX)
        XCTAssertEqual(harness.log.commands.last?.kind, .replace(range: 31..<31, replacement: "X"))
        XCTAssertEqual(try runs(session, Self.secondID, "bold"), ["bold wordsX"])
        try await assertConsistent(harness, localCommands: 1)

        // A toggle at a caret writes nothing; the next text carries it.
        let end = try range(session, Self.firstID, 16)
        setSelection(harness, end)
        let toggledBold = await harness.run { harness.input.toggleMark("bold") }
        XCTAssertTrue(toggledBold)
        XCTAssertEqual(harness.log.commands.count, 1)
        XCTAssertEqual(harness.input.activeMarks, [bold])
        let typedZ = await harness.run { harness.input.replace(range: end, with: "Z") }
        XCTAssertTrue(typedZ)
        XCTAssertEqual(harness.log.commands.last?.kind, .replace(range: 16..<16, replacement: "Z", marks: [bold]))
        XCTAssertEqual(try runs(session, Self.firstID, "bold"), ["Z"])
        try await assertConsistent(harness, localCommands: 2)

        // A link does not grow from its end (BlockNote's `inclusive: false`).
        try select(harness, from: (Self.thirdID, 0), to: (Self.thirdID, 5))
        let targetLink = try XCTUnwrap(harness.input.linkTarget())
        let linkApplied = await harness.run {
            harness.input.applyLink(label: "Third", url: "example.com", to: targetLink)
        }
        XCTAssertTrue(linkApplied)
        let r3 = try range(session, Self.thirdID, 5)
        setSelection(harness, r3)
        XCTAssertEqual(harness.input.activeMarks, [])
        let typedExcl = await harness.run {
            harness.input.replace(range: r3, with: "!")
        }
        XCTAssertTrue(typedExcl)
        XCTAssertEqual(harness.log.commands.last?.kind, .replace(range: 5..<5, replacement: "!", marks: []))
        XCTAssertEqual(try runs(session, Self.thirdID, "link"), ["Third"])
        try await assertConsistent(harness, localCommands: 4)
    }

    // MARK: - Hygiene

    func testAThemeChangeWritesNoTransaction() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try select(harness, from: (Self.firstID, 0), to: (Self.firstID, 5))
        let colorSet = await harness.run { harness.input.setColor(NativeMark.textColor, name: "blue") }
        XCTAssertTrue(colorSet)
        let codeSet = await harness.run { harness.input.toggleMark("code") }
        XCTAssertTrue(codeSet)
        let revision = await session.engine { $0.revision }
        let journal = try XCTUnwrap(harness.store.restore(for: harness.scope)).manifest.journal.count
        let storage = NSAttributedString(attributedString: harness.view.textStorage)

        // Light/dark alone: dynamic colours resolve at draw time; storage is untouched.
        harness.view.overrideUserInterfaceStyle = .dark
        session.surface.updatePresentation(
            traits: session.surface.traits.modifyingTraits { $0.userInterfaceStyle = .dark },
            labels: session.surface.labels)
        XCTAssertTrue(harness.view.textStorage.isEqual(to: storage))
        // A Dynamic Type change restyles storage, still without a transaction.
        session.surface.updatePresentation(
            traits: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge),
            labels: session.surface.labels)
        XCTAssertFalse(harness.view.textStorage.isEqual(to: storage))
        let currentRevision = await session.engine { $0.revision }
        XCTAssertEqual(currentRevision, revision)
        XCTAssertEqual(try XCTUnwrap(harness.store.restore(for: harness.scope)).manifest.journal.count, journal)
        try await assertConsistent(harness, localCommands: 2)
    }

    func testNoMarkerCharactersReachTheReplicaText() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let before = texts(session)
        try select(harness, from: (Self.firstID, 0), to: (Self.thirdID, 5))
        for key in NativeMark.toggles {
            let toggled = await harness.run { harness.input.toggleMark(key) }
            XCTAssertTrue(toggled)
        }
        let target = try XCTUnwrap(harness.input.linkTarget())
        let applied = await harness.run { harness.input.applyLink(label: target.label, url: "example.com", to: target) }
        XCTAssertTrue(applied)
        XCTAssertEqual(texts(session), before)
        XCTAssertEqual(try replay(harness).map { text(of: $0) }, before, "the replica text has no marker characters")
        XCTAssertTrue(session.surface.blocks.prefix(2).allSatisfy { $0.runs.allSatisfy { $0.marks.count == 6 } })
        try await assertConsistent(harness, localCommands: NativeMark.toggles.count + 1)
    }

    func testRelaunchReplaysEveryMark() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        try select(harness, from: (Self.firstID, 0), to: (Self.secondID, 6))
        let underline = await harness.run { harness.input.toggleMark("underline") }
        XCTAssertTrue(underline)
        let color = await harness.run { harness.input.setColor(NativeMark.backgroundColor, name: "green") }
        XCTAssertTrue(color)
        let r = try range(harness.session, Self.thirdID, 16)
        setSelection(harness, r)
        let italic = await harness.run { harness.input.toggleMark("italic") }
        XCTAssertTrue(italic)
        let replaced = await harness.run { harness.input.replace(range: r, with: "!") }
        XCTAssertTrue(replaced)
        try await assertConsistent(harness, localCommands: 3)

        let reopened = try unwrapped(try await NativeEditorSession.restore(store: harness.store, scope: harness.scope))
        addTeardownBlock { await reopened.close().value }
        XCTAssertEqual(reopened.surface.blocks, harness.session.surface.blocks)
        let reopenedRevision = await reopened.engine { $0.revision }
        let sessionRevision = await harness.session.engine { $0.revision }
        XCTAssertEqual(reopenedRevision, sessionRevision)
        XCTAssertTrue(
            reopened.textView.textStorage.isEqual(
                to: AttributedDocumentProjection.attributedString(
                    blocks: harness.session.surface.blocks, traits: reopened.surface.traits,
                    labels: reopened.surface.labels)))
    }

    // MARK: - Keyboard Shortcuts (G09)

    func testHardwareFormattingShortcutsAndCanPerformAction() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        try select(harness, from: (Self.firstID, 0), to: (Self.firstID, 5))

        let commands = try XCTUnwrap(harness.view.keyCommands)
        func find(_ input: String, _ modifiers: UIKeyModifierFlags) -> UIKeyCommand? {
            commands.first { $0.input == input && $0.modifierFlags == modifiers }
        }
        let boldCmd = try XCTUnwrap(find("b", .command))
        let italicCmd = try XCTUnwrap(find("i", .command))
        let underlineCmd = try XCTUnwrap(find("u", .command))
        let strikeCmd = try XCTUnwrap(find("x", [.command, .shift]))
        let codeCmd = try XCTUnwrap(find("e", .command))
        let linkCmd = try XCTUnwrap(find("k", .command))

        var requestedLink: NativeLinkTarget?
        harness.input.onRequestLinkEdit = { requestedLink = $0 }
        for cmd in [boldCmd, italicCmd, underlineCmd, strikeCmd, codeCmd, linkCmd] {
            XCTAssertTrue(harness.view.canPerformAction(try XCTUnwrap(cmd.action), withSender: nil))
        }
        XCTAssertTrue(
            harness.view.canPerformAction(#selector(UIResponderStandardEditActions.toggleBoldface(_:)), withSender: nil)
        )
        XCTAssertTrue(
            harness.view.canPerformAction(#selector(UIResponderStandardEditActions.toggleItalics(_:)), withSender: nil))
        XCTAssertTrue(
            harness.view.canPerformAction(
                #selector(UIResponderStandardEditActions.toggleUnderline(_:)), withSender: nil))

        for (action, key) in [
            (try XCTUnwrap(boldCmd.action), "bold"),
            (try XCTUnwrap(italicCmd.action), "italic"),
            (try XCTUnwrap(underlineCmd.action), "underline"),
            (try XCTUnwrap(strikeCmd.action), "strike"),
            (try XCTUnwrap(codeCmd.action), "code"),
        ] {
            _ = await harness.run {
                harness.view.perform(action)
                return true
            }
            XCTAssertEqual(try runs(harness.session, Self.firstID, key), ["First"])
        }

        _ = harness.view.perform(try XCTUnwrap(linkCmd.action))
        XCTAssertEqual(requestedLink?.label, "First")

        // Scoped source surfaces and non-editable views reject formatting shortcuts.
        harness.input.sourceKind = .mathBlock
        XCTAssertFalse(harness.view.canPerformAction(try XCTUnwrap(boldCmd.action), withSender: nil))
        XCTAssertFalse(harness.view.canPerformAction(try XCTUnwrap(linkCmd.action), withSender: nil))
        harness.input.sourceKind = nil
        harness.view.isEditable = false
        XCTAssertFalse(harness.view.canPerformAction(try XCTUnwrap(boldCmd.action), withSender: nil))
        XCTAssertFalse(
            (harness.view.keyCommands ?? []).contains { $0.input == "b" && $0.modifierFlags == .command })
    }

    // MARK: - Helpers

    private func range(_ session: NativeEditorSession, _ id: String, _ offset: Int) throws -> NSRange {
        NSRange(location: try location(session, id, offset), length: 0)
    }

    /// The texts of the runs carrying `key`.
    private func runs(_ session: NativeEditorSession, _ id: String, _ key: String) throws -> [String] {
        try block(session, id).runs.filter { $0.marks.contains { $0.key == key } }.map(\.text)
    }

    /// Every recorded change is a `.text` delta that rewrites a range with the
    /// text it already held, and the block texts never changed.
    private func assertMarksOnly(
        _ recorder: PatchLog, session: NativeEditorSession, texts expected: [String], file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(recorder.patches.isEmpty, file: file, line: line)
        for change in recorder.patches.flatMap(\.changes) {
            guard case .text(_, let deltas) = change else {
                return XCTFail("not a marks-only patch: \(change)", file: file, line: line)
            }
            XCTAssertTrue(deltas.allSatisfy { $0.range.count == $0.replacement.utf16.count }, file: file, line: line)
        }
        XCTAssertEqual(session.surface.blocks.map { text(of: $0) }, expected, file: file, line: line)
    }
}

/// The formatting bar's shape. A regular width fits the bar to its buttons and centres it, so the
/// page does not end in a band of empty glass; a compact one keeps the full-width scrolling strip,
/// which is the only way its buttons fit on a phone at all.
@MainActor
final class FormattingBarLayoutTests: XCTestCase {
    func testTheBarFitsItsButtonsAtARegularWidth() {
        XCTAssertTrue(formattingBarFitsItsButtons(sizeClass: .regular))
    }

    func testTheBarKeepsItsFullWidthStripAtACompactWidth() {
        XCTAssertFalse(formattingBarFitsItsButtons(sizeClass: .compact))
    }

    func testDraggingThePageLowersTheKeyboard() {
        XCTAssertEqual(NativeTextView().keyboardDismissMode, .interactive)
    }

    func testAnUnresolvedWidthKeepsTheFullWidthStrip() {
        XCTAssertFalse(formattingBarFitsItsButtons(sizeClass: nil))
    }
}

/// The formatting bar fades only the ends that have more behind them.
final class ScrollEdgeFadeTests: XCTestCase {
    func testOnlyAnEndWithMoreBehindItFades() {
        let start = ScrollEdgeFade(offset: 0, contentWidth: 600, containerWidth: 300)
        XCTAssertTrue(!start.leading && start.trailing)
        let middle = ScrollEdgeFade(offset: 100, contentWidth: 600, containerWidth: 300)
        XCTAssertTrue(middle.leading && middle.trailing)
        let end = ScrollEdgeFade(offset: 299.7, contentWidth: 600, containerWidth: 300)
        XCTAssertTrue(end.leading && !end.trailing)
        let fits = ScrollEdgeFade(offset: 0, contentWidth: 300, containerWidth: 300)
        XCTAssertTrue(!fits.leading && !fits.trailing)
    }
}

/// The format bar's U / S / A are text where its other controls are glyphs: they ride Dynamic
/// Type, but inside a circle whose size never changes, so they stop growing once they would
/// outgrow it. The bar's glyphs (`scales: false`) do not grow at all.
final class FormattingBarLetterSizeTests: XCTestCase {
    func testALetterThatFitsKeepsItsOwnSize() {
        XCTAssertEqual(formattingBarLetterSize(scaled: 17, circle: 44), 17)
    }

    func testALetterStopsGrowingAtTheCircle() {
        for circle in [DocsSpacing.controlHeight, DocsSpacing.controlHeight(mac: true)] {
            let capped = formattingBarLetterSize(scaled: 400, circle: circle)
            XCTAssertLessThan(capped, circle, "a letter never fills its circle edge to edge")
            XCTAssertGreaterThanOrEqual(capped, DocsTypographySpec.macChromeSize(.body), "nor shrinks below today's")
        }
    }
}
