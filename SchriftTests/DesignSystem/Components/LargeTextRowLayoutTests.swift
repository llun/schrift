import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

/// At accessibility text sizes, what trails a title or name gets its own line: sharing one breaks
/// words or cuts them off. Measured, with the default size as the control.
@MainActor
final class LargeTextRowLayoutTests: XCTestCase {
    private func height<Content: View>(_ size: DynamicTypeSize, _ content: Content) -> CGFloat {
        UIHostingController(
            rootView: content.dynamicTypeSize(size).environment(LocalizationStore())
        )
        .sizeThatFits(in: CGSize(width: 402 - 2 * DocsSpacing.gutter, height: 5000)).height
    }

    /// One line of the caption, the smallest text any of these rows moves.
    private func line(_ size: DynamicTypeSize) -> CGFloat {
        height(size, Text("4").font(DocsFont.caption)) - 1
    }

    private func assertAddsALine<Content: View>(
        _ name: String, file: StaticString = #filePath, line callLine: UInt = #line, _ content: (Bool) -> Content
    ) {
        let large = height(.accessibility5, content(true)) - height(.accessibility5, content(false))
        XCTAssertGreaterThanOrEqual(large, line(.accessibility5), name, file: file, line: callLine)
        let normal = height(.large, content(true)) - height(.large, content(false))
        XCTAssertLessThan(normal, line(.large), "\(name) at the default size", file: file, line: callLine)
    }

    func testThePageCountGetsItsOwnLine() {
        assertAddsALine("DocRow") {
            DocRow(title: "Notes", date: "1h", excerpt: "Plan", pageCount: $0 ? 4 : 0)
        }
        assertAddsALine("SubpageRow") { SubpageRow(document: document(subpages: $0 ? 4 : 0)) }
    }

    func testTheHeadersStatusGetsItsOwnLine() {
        assertAddsALine("EditorDocumentHeader") { shown in
            EditorDocumentHeader(title: "Notes", onEditTitle: nil, reach: .public, peers: []) {
                if shown { Text("Now").font(DocsFont.footnote) }
            }
        }
    }

    func testTheReachGlyphLeavesTheTitleItsWidth() {
        let title = "Chromatic Evolution"
        let shared = height(.accessibility5, DocRow(title: title, reach: .public, date: "1h"))
        let restricted = height(.accessibility5, DocRow(title: title, reach: .restricted, date: "1h"))
        XCTAssertEqual(shared, restricted, accuracy: 4)
    }

    func testTheYouSuffixLeavesTheNameItsWidth() {
        func row(_ you: Bool) -> CGFloat {
            height(
                .accessibility5,
                ShareMemberRow(name: "Camille Moreau", email: "cm@example.org", role: "Reader", isCurrentUser: you))
        }
        let you = height(.accessibility5, Text("(you)").font(DocsFont.caption))
        XCTAssertEqual(row(true), row(false) + you, accuracy: 2)
    }

    private func document(subpages: Int) -> SchriftCore.Document {
        SchriftCore.Document(
            id: UUID(), title: "A", abilities: DocumentAbilities(), linkReach: .restricted, linkRole: .reader,
            isFavorite: false, depth: 1, numchild: subpages, path: "0001", createdAt: .now, updatedAt: .now,
            userRole: .owner, creator: nil)
    }
}
