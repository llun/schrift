import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// At accessibility text sizes a member row's name, email and role control cannot share one
/// line without clipping or overlapping, so the role moves under the identity. Measured, not
/// restated: `sizeThatFits` on the row against the identity text's own height plus the role's
/// 44pt target — a row that stayed horizontal can satisfy neither.
@MainActor
final class ShareMemberRowLayoutTests: XCTestCase {
    /// An iPhone 17's content column, less the list's own gutters.
    private let screen = CGSize(width: 402 - 2 * DocsSpacing.gutter, height: 874)
    /// One point of slack, as in the other geometry tests: what this guards against is a whole
    /// line, not a sub-pixel.
    private let roundingSlack: CGFloat = 1

    private let memberName = "Camille Moreau"
    private let email = "camille.moreau@beta.gouv.fr"
    /// The size the row leads its avatar at, before Dynamic Type.
    private let avatarSide: CGFloat = 40

    private func row(typeSize: DynamicTypeSize) -> CGSize {
        let host = UIHostingController(
            rootView: ShareMemberRow(name: memberName, email: email, role: "Reader", isCurrentUser: true)
                .dynamicTypeSize(typeSize)
                .environment(LocalizationStore()))
        return host.sizeThatFits(in: screen)
    }

    /// The name and email alone, at the width the avatar leaves them, so the role's own line
    /// is the only difference from the row's height. The avatar grows with the text, which only
    /// narrows this column further: measuring it at its base side can lower the threshold, never
    /// raise it.
    private func identityHeight(typeSize: DynamicTypeSize) -> CGFloat {
        let textWidth = screen.width - avatarSide - DocsSpacing.spaceSM
        let host = UIHostingController(
            rootView: VStack(alignment: .leading, spacing: 0) {
                Text(memberName).docsScaledFont(size: 16, weight: .semibold, relativeTo: .callout)
                Text(email).font(DocsFont.footnote)
            }
            .dynamicTypeSize(typeSize))
        return host.sizeThatFits(in: CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
    }

    func testTheRoleGetsItsOwnLineAtAccessibilitySizes() {
        let size = row(typeSize: .accessibility5)

        XCTAssertGreaterThanOrEqual(
            size.height, identityHeight(typeSize: .accessibility5) + DocsSpacing.rowMinHeight - roundingSlack,
            "stacked, the role's 44pt target sits under the name and email rather than beside them")
    }

    /// The reflow may not buy that height by widening the row past the column.
    func testTheRowStaysInsideTheColumnAtEveryTextSize() {
        for typeSize in [DynamicTypeSize.large, .accessibility1, .accessibility5] {
            XCTAssertLessThanOrEqual(row(typeSize: typeSize).width, screen.width + roundingSlack, "\(typeSize)")
        }
    }

    /// The negative control: at the default size the row is one line, so the assertion above
    /// fails for it — proving it can tell the two layouts apart.
    func testTheDefaultSizeRowDoesNotGetThatExtraLine() {
        XCTAssertLessThan(
            row(typeSize: .large).height, identityHeight(typeSize: .large) + DocsSpacing.rowMinHeight - roundingSlack,
            "a horizontal row measures max(identity, role), not their sum")
    }
}
