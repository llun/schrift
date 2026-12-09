import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

final class DocsTypographySpecTests: XCTestCase {
    /// The handoff's point sizes are the HIG defaults at the Large content size,
    /// which is what lets every token ride a system text style without changing
    /// how the app looks at the default text size. If a token's size and its
    /// style's default ever disagree, the app silently stops matching the
    /// handoff at the size most users run.
    func testEveryTokenSizeEqualsItsTextStyleDefaultAtTheLargeContentSize() {
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        let specs: [(String, TypographySpec)] = [
            ("largeTitle", DocsTypographySpec.largeTitle),
            ("title1", DocsTypographySpec.title1),
            ("title2", DocsTypographySpec.title2),
            ("headline", DocsTypographySpec.headline),
            ("body", DocsTypographySpec.body),
            ("callout", DocsTypographySpec.callout),
            ("subhead", DocsTypographySpec.subhead),
            ("footnote", DocsTypographySpec.footnote),
            ("caption", DocsTypographySpec.caption),
            ("code", DocsTypographySpec.code),
        ]
        for (name, spec) in specs {
            let system = UIFont.preferredFont(
                forTextStyle: uiFontTextStyle(for: spec.textStyle), compatibleWith: traits)
            XCTAssertEqual(spec.size, system.pointSize, "\(name) drifted from its text style's default size")
        }
    }

    /// The editor's UIKit fonts must grow with the user's text-size setting;
    /// at the default size they must still be exactly the handoff's size.
    func testScaledUIFontGrowsWithTheTextSizeAndIsNeutralAtLarge() {
        let spec = DocsTypographySpec.body
        let base = UIFont.systemFont(ofSize: spec.size)

        let atLarge = scaledUIFont(base, for: spec, dynamicTypeSize: .large)
        let atAccessibility = scaledUIFont(base, for: spec, dynamicTypeSize: .accessibility3)

        XCTAssertEqual(atLarge.pointSize, spec.size)
        XCTAssertGreaterThan(atAccessibility.pointSize, atLarge.pointSize)
    }

    /// A larger Dynamic Type size never yields a smaller font: across every `DynamicTypeSize`, in order,
    /// the scaled point size is non-decreasing and the largest size is strictly bigger than the smallest.
    func testScaledUIFontNeverShrinksAsTheTextSizeGrows() {
        let spec = DocsTypographySpec.body
        let base = UIFont.systemFont(ofSize: spec.size)
        let sizes = DynamicTypeSize.allCases.map { scaledUIFont(base, for: spec, dynamicTypeSize: $0).pointSize }

        XCTAssertEqual(sizes, sizes.sorted(), "a larger text size must never render smaller text")
        XCTAssertGreaterThan(try XCTUnwrap(sizes.last), try XCTUnwrap(sizes.first))
    }

    /// On the Mac a document's title, cards and tables are drawn at the same token sizes as the
    /// editor's prose, so the title (title1) is never smaller than an H1 (also title1).
    func testDocumentFontsOnTheMacUseTheTokenSizeAtTheDefaultTextSize() {
        let large = UITraitCollection(preferredContentSizeCategory: .large)
        for spec in [DocsTypographySpec.body, DocsTypographySpec.subhead, DocsTypographySpec.footnote] {
            XCTAssertEqual(DocsDocumentFont.uiFont(spec, compatibleWith: large, mac: true).pointSize, spec.size)
        }
        let bigger = UITraitCollection(preferredContentSizeCategory: .extraExtraLarge)
        XCTAssertGreaterThan(
            DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: bigger, mac: true).pointSize,
            DocsTypographySpec.body.size, "the Mac's document fonts still follow the text size")
        XCTAssertEqual(
            DocsDocumentFont.macSize(DocsTypographySpec.body, compatibleWith: bigger),
            DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: bigger, mac: true).pointSize,
            accuracy: 0.01, "the reading page's SwiftUI size matches the UIKit size at every text size")
    }
}
