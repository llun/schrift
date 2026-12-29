import Foundation
import XCTest

@testable import SchriftCore

/// The watch is sent the cached body with the formulas Docs' export leaves out, from pages
/// written on the web (`BlockNoteSourceCaptures`).
@MainActor
final class WatchMathTests: XCTestCase {
    private let store = ReplicaStore(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))

    private func page(_ name: String) throws -> (page: WatchMathPage?, exported: String) {
        let fixture = try XCTUnwrap(BlockNoteSourceCaptures.fixtures.first { $0.name == name }, name)
        let scope = ReplicaScope(
            serverOrigin: "https://docs.example", ownerUserID: UUID(), org: "org", documentID: UUID())
        let checkpoint = try XCTUnwrap(Data(base64Encoded: fixture.update))
        _ = try store.create(for: scope, checkpoint: checkpoint)
        return (WatchMathPage(try XCTUnwrap(store.restore(for: scope))), fixture.markdown)
    }

    private func shown(_ markdown: String) -> [WatchReaderLine] {
        watchReaderLines(
            parseEditorBlocks(markdown),
            labels: WatchReaderLabels(
                image: "Image", attachment: "Attachment", checked: "Done", unchecked: "Not done",
                pending: "Pending", readOnly: "Read-only"))
    }

    func testAFormulaStandsBetweenTheWordsAroundIt() throws {
        let (page, exported) = try page("mathBlockBasic")
        XCTAssertEqual(shown(exported).map(\.text), ["Before", "After"])
        let lines = shown(try XCTUnwrap(page).markdown(for: exported))
        XCTAssertEqual(lines.map(\.text), ["Before", #"\int_0^1 x^2 \, dx = \frac{1}{3}"#, "After"])
        XCTAssertEqual(lines.map(\.kind), [.paragraph, .code, .paragraph])
    }

    func testAFormulaInAToggleIsACodeLineToo() throws {
        let (page, exported) = try page("nestedUnderToggle")
        let lines = shown(try XCTUnwrap(page).markdown(for: exported))
        XCTAssertEqual(lines.map(\.kind), [.bullet, .code, .unknown])
        XCTAssertEqual(lines[1].text, "x^2")
    }

    /// Every web page with a formula: the formulas are added and no other line changes.
    func testOnlyFormulasAreAdded() throws {
        var pages = 0
        for fixture in BlockNoteSourceCaptures.fixtures {
            let (page, exported) = try page(fixture.name)
            guard let page else { continue }
            pages += 1
            let lines = shown(page.markdown(for: exported))
            XCTAssertTrue(lines.contains { $0.kind == .code }, fixture.name)
            var expected = shown(exported).map(\.text)
            // Docs' export drops a whole column group once a column holds only a formula.
            if fixture.name == "columns2SourceOnlyCol1" { expected.insert("Two", at: 1) }
            XCTAssertEqual(lines.filter { $0.kind != .code }.map(\.text), expected, fixture.name)
        }
        XCTAssertEqual(pages, 14)
    }

    func testAPageWithoutAFormulaToShowIsLeftAlone() throws {
        for name in ["mathBlockEmpty", "mathBlockBlank", "diagramBasic", "inlineMathBasic"] {
            XCTAssertNil(try page(name).page, name)
        }
    }

    func testAnOlderOrNewerCachedBodyIsLeftAlone() throws {
        let page = try XCTUnwrap(page("mathBlockBasic").page)
        XCTAssertEqual(page.markdown(for: "Before\n\nAfter, edited"), "Before\n\nAfter, edited")
    }
}
