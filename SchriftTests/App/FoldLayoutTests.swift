import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

final class FoldLayoutTests: XCTestCase {
    // The iPhone Duo unfolded in landscape: 951pt wide, crease down the middle.
    private let width: CGFloat = 951
    private let crease = CGRect(x: 473, y: 0, width: 6, height: 669)

    func testFindsAVerticalCreaseAndClipsItToTheView() {
        XCTAssertEqual(FoldLayout.verticalFold(in: [crease], width: width), 473...479)
        XCTAssertEqual(
            FoldLayout.verticalFold(in: [CGRect(x: -2, y: 0, width: 6, height: 600)], width: width), 0...4)
    }

    func testIgnoresHorizontalCreasesAndOnesOutsideTheView() {
        XCTAssertNil(FoldLayout.verticalFold(in: [CGRect(x: 0, y: 330, width: 669, height: 6)], width: 669))
        XCTAssertNil(FoldLayout.verticalFold(in: [crease.offsetBy(dx: 600, dy: 0)], width: width))
        XCTAssertNil(FoldLayout.verticalFold(in: [], width: width))
        // Wholly off the leading edge: an unguarded clip would build the invalid range 0...-4 and trap.
        XCTAssertNil(FoldLayout.verticalFold(in: [CGRect(x: -10, y: 0, width: 6, height: 600)], width: width))
        XCTAssertNil(FoldLayout.verticalFold(in: [CGRect(x: -6, y: 0, width: 6, height: 600)], width: width))
    }

    func testClipsACreaseRunningPastTheTrailingEdge() {
        XCTAssertEqual(
            FoldLayout.verticalFold(in: [CGRect(x: 949, y: 0, width: 6, height: 600)], width: width), 949...951)
    }

    func testSkipsRegionsThatAreNotVerticalCreases() {
        let horizontal = CGRect(x: 0, y: 330, width: 951, height: 6)
        XCTAssertEqual(FoldLayout.verticalFold(in: [horizontal, crease], width: width), 473...479)
    }

    func testClearanceMovesContentToTheWiderSide() {
        XCTAssertEqual(
            FoldLayout.clearance(fold: 473...479, width: width),
            EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 478))
        XCTAssertEqual(
            FoldLayout.clearance(fold: 300...306, width: width),
            EdgeInsets(top: 0, leading: 306, bottom: 0, trailing: 0))
        // A dead-centre crease keeps content on the leading side.
        XCTAssertEqual(
            FoldLayout.clearance(fold: 472.5...478.5, width: width),
            EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 478.5))
    }

    func testPanesTakeASideOfTheCreaseEach() {
        let panes = FoldLayout.panes(.init(span: 473...479, width: width))
        XCTAssertEqual(panes, FoldLayout.Panes(leading: 473, gap: 6, trailing: 472))
    }

    func testNoPanesWithoutAFoldOrWithASideTooNarrowToRead() {
        XCTAssertNil(FoldLayout.panes(nil))
        // A window that only touches the crease.
        XCTAssertNil(FoldLayout.panes(.init(span: 949...951, width: width)))
        XCTAssertNil(FoldLayout.panes(.init(span: 0...4, width: width)))
        // Room for exactly the narrowest phone on the smaller side, and a point less.
        XCTAssertNotNil(FoldLayout.panes(.init(span: 320...326, width: width)))
        XCTAssertNil(FoldLayout.panes(.init(span: 319...325, width: width)))
    }

    /// A screen with panes still keeps off a crease that leaves no room for two.
    func testContentKeepsToTheWiderSideOnlyWhenThereAreNoPanes() {
        XCTAssertEqual(FoldLayout.paneFallbackClearance(nil), EdgeInsets())
        XCTAssertEqual(FoldLayout.paneFallbackClearance(.init(span: 473...479, width: width)), EdgeInsets())
        XCTAssertEqual(
            FoldLayout.paneFallbackClearance(.init(span: 200...206, width: width)),
            EdgeInsets(top: 0, leading: 206, bottom: 0, trailing: 0))
    }

    /// One path serves both shapes: what is open beside the list is what is pushed once folded.
    func testThePageBesideProfileIsTheOneItsPathHolds() {
        var path: [ProfileRoute] = []
        XCTAssertEqual(path.openPage, .account)
        path.openPage = .attachments
        XCTAssertEqual(path, [.attachments])
    }
}
