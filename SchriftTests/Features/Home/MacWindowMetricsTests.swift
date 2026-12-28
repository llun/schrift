import SwiftUI
import UIKit
import XCTest

@testable import Schrift

/// The Mac window's minimum size, the sidebar width band it is built from, and shared buttons
/// without the Mac's own frame.
final class MacWindowMetricsTests: XCTestCase {
    /// The window cannot be dragged so small that the sidebar's narrowest and the editor's reading
    /// column no longer fit side by side: that is what makes a document unreadable rather than small.
    func testTheMinimumWindowFitsTheNarrowestSidebarBesideTheReadingColumn() {
        XCTAssertEqual(macWindowMinimumSize.width, MacSidebarWidth.minimum + DocsSpacing.readingColumnWidth)
        XCTAssertGreaterThanOrEqual(
            macWindowMinimumSize.width - MacSidebarWidth.minimum, DocsSpacing.readingColumnWidth)
        XCTAssertEqual(macWindowMinimumSize.height, 520, "the Settings sheet's own minimum height")
    }

    func testTheSidebarWidthBandIsOrdered() {
        XCTAssertLessThanOrEqual(MacSidebarWidth.minimum, MacSidebarWidth.ideal)
        XCTAssertLessThanOrEqual(MacSidebarWidth.ideal, MacSidebarWidth.maximum)
    }

    /// A sheet does not inherit the window's borderless style, and a view hosted alone has none
    /// either. The Mac's own frame around a button makes it wider than its label.
    @MainActor
    func testSharedButtonsDrawNoSystemFrameWhereNoStyleIsInherited() {
        func width(_ view: some View) -> CGFloat {
            UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 600, height: 600)).width
        }
        let button = DocsButton(title: "Restore", variant: .secondary, size: .small, pill: true, action: {})
        XCTAssertEqual(width(button), width(button.buttonStyle(.plain)), accuracy: 0.5)
        let toast = Toast(message: "Restored", actionLabel: "Open", action: {})
        XCTAssertEqual(width(toast), width(toast.buttonStyle(.plain)), accuracy: 0.5)
    }
}
