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

    /// A document's title, cards and tables are drawn at the same token sizes as the editor's
    /// prose, so the title (title1) is never smaller than an H1 (also title1).
    func testDocumentFontsUseTheTokenSizeAtTheDefaultTextSize() {
        let large = UITraitCollection(preferredContentSizeCategory: .large)
        for spec in [DocsTypographySpec.body, DocsTypographySpec.subhead, DocsTypographySpec.footnote] {
            XCTAssertEqual(DocsDocumentFont.uiFont(spec, compatibleWith: large).pointSize, spec.size)
        }
        let bigger = UITraitCollection(preferredContentSizeCategory: .extraExtraLarge)
        XCTAssertGreaterThan(
            DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: bigger).pointSize,
            DocsTypographySpec.body.size, "the document fonts still follow the text size")
    }

    /// Page text is Charter on iPhone, iPad and Mac; the app chrome (`DocsFont`) stays SF Pro.
    func testDocumentTextResolvesToCharter() {
        for spec in [
            DocsTypographySpec.title1, DocsTypographySpec.title2, DocsTypographySpec.headline,
            DocsTypographySpec.body,
        ] {
            XCTAssertEqual(DocsDocumentFont.face(spec).familyName, "Charter")
        }
    }

    /// Bold and italic marks pick Charter's own faces, so a run never gets a synthesised slant.
    func testBoldAndItalicResolveToCharterFaces() {
        XCTAssertEqual(DocsDocumentFont.face(DocsTypographySpec.body).fontName, "Charter-Roman")
        XCTAssertEqual(DocsDocumentFont.face(DocsTypographySpec.body, italic: true).fontName, "Charter-Italic")
        XCTAssertEqual(DocsDocumentFont.face(DocsTypographySpec.title1).fontName, "Charter-Bold")
        XCTAssertEqual(DocsDocumentFont.face(DocsTypographySpec.title1, italic: true).fontName, "Charter-BoldItalic")
    }

    /// The editor adds bold/italic to a run's font descriptor; that must stay inside Charter.
    func testSymbolicTraitsStayInsideCharter() throws {
        let roman = DocsDocumentFont.face(DocsTypographySpec.body)
        let bold = UIFont(
            descriptor: try XCTUnwrap(roman.fontDescriptor.withSymbolicTraits(.traitBold)), size: roman.pointSize)
        XCTAssertEqual(bold.fontName, "Charter-Bold")
        let italic = UIFont(
            descriptor: try XCTUnwrap(roman.fontDescriptor.withSymbolicTraits(.traitItalic)), size: roman.pointSize)
        XCTAssertEqual(italic.fontName, "Charter-Italic")
    }

    /// Code and inline code stay monospaced, and the face change leaves every size alone.
    func testCodeStaysMonospacedAndSizesAreUnchanged() {
        let large = UITraitCollection(preferredContentSizeCategory: .large)
        let code = DocsDocumentFont.uiFont(DocsTypographySpec.code, design: .monospaced, compatibleWith: large)
        XCTAssertTrue(code.fontDescriptor.symbolicTraits.contains(.traitMonoSpace))
        XCTAssertEqual(code.pointSize, DocsTypographySpec.code.size)
        for spec in [
            DocsTypographySpec.title1, DocsTypographySpec.title2, DocsTypographySpec.headline,
            DocsTypographySpec.body,
        ] {
            XCTAssertEqual(DocsDocumentFont.uiFont(spec, compatibleWith: large).pointSize, spec.size)
        }
    }

    /// The Mac draws text a step larger than iOS: the page about 15% over the handoff's sizes and the
    /// chrome a step over the Mac's own text styles, keeping each ramp's order (a title stays above an H2,
    /// a headline above a footnote). iPhone and iPad keep the handoff's sizes.
    func testMacTextIsAStepLargerAndKeepsItsHierarchy() {
        XCTAssertEqual(DocsTypographySpec.documentSize(17, mac: false), 17)
        XCTAssertEqual(DocsTypographySpec.documentSize(17, mac: true), 20)
        XCTAssertEqual(DocsTypographySpec.documentSize(28, mac: true), 32)
        let document = ([34, 28, 22, 17, 16, 15, 13, 12] as [CGFloat]).map {
            DocsTypographySpec.documentSize($0, mac: true)
        }
        XCTAssertEqual(document, document.sorted(by: >), "the Mac page keeps its size order")
        let chrome = [Font.TextStyle.largeTitle, .title, .title2, .headline, .callout, .subheadline, .footnote]
            .map(DocsTypographySpec.macChromeSize)
        XCTAssertEqual(chrome, [30, 26, 20, 15, 14, 13, 12])
        XCTAssertEqual(DocsTypographySpec.macChromeSize(.body), 15, "Mac body chrome is a step above its 13pt default")
    }

    /// Fails if either the Mac ×1.15 size step or Dynamic Type scaling stops applying to document
    /// fonts: checks unscaled handoff sizes at `.large`, exact `UIFontMetrics` scaling at an
    /// accessibility size, and the Mac ×1.15 step on both `.large` and accessibility sizes.
    func testDocumentFontsPreserveMacScaleAndDynamicTypeScaling() {
        let large = UITraitCollection(preferredContentSizeCategory: .large)
        let accessible = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge)
        let cases: [(name: String, spec: TypographySpec, handoffSize: CGFloat, design: Font.Design?)] = [
            ("title1", DocsTypographySpec.title1, 28, nil),
            ("title2", DocsTypographySpec.title2, 22, nil),
            ("headline", DocsTypographySpec.headline, 17, nil),
            ("body", DocsTypographySpec.body, 17, nil),
            ("code", DocsTypographySpec.code, 15, .monospaced),
        ]

        for (name, spec, handoffSize, design) in cases {
            let metrics = UIFontMetrics(forTextStyle: uiFontTextStyle(for: spec.textStyle))

            let currentBase = DocsTypographySpec.documentSize(handoffSize)
            let atLarge = DocsDocumentFont.uiFont(spec, design: design, compatibleWith: large)
            let atAccessible = DocsDocumentFont.uiFont(spec, design: design, compatibleWith: accessible)
            XCTAssertEqual(atLarge.pointSize, currentBase, accuracy: 0.01, "\(name) at .large")
            XCTAssertEqual(
                atAccessible.pointSize, metrics.scaledValue(for: currentBase, compatibleWith: accessible),
                accuracy: 0.5, "\(name) at .accessibilityExtraLarge")  // the system monospaced face rounds to whole points
            XCTAssertGreaterThan(atAccessible.pointSize, atLarge.pointSize, "\(name) grows with Dynamic Type")

            let iosSpec = TypographySpec(
                size: DocsTypographySpec.documentSize(handoffSize, mac: false),
                weight: spec.weight, textStyle: spec.textStyle)
            let macSize = DocsTypographySpec.documentSize(handoffSize, mac: true)
            let macSpec = TypographySpec(size: macSize, weight: spec.weight, textStyle: spec.textStyle)
            XCTAssertEqual(macSize, (handoffSize * 1.15).rounded(), "\(name) Mac ×1.15 step")
            XCTAssertGreaterThan(macSize, handoffSize, "\(name) Mac step is larger than iOS")

            let iosLarge = DocsDocumentFont.uiFont(iosSpec, design: design, compatibleWith: large)
            let macLarge = DocsDocumentFont.uiFont(macSpec, design: design, compatibleWith: large)
            XCTAssertEqual(iosLarge.pointSize, handoffSize, accuracy: 0.01, "\(name) iOS .large")
            XCTAssertEqual(macLarge.pointSize, macSize, accuracy: 0.01, "\(name) Mac .large")

            let iosAccessible = DocsDocumentFont.uiFont(iosSpec, design: design, compatibleWith: accessible)
            let macAccessible = DocsDocumentFont.uiFont(macSpec, design: design, compatibleWith: accessible)
            XCTAssertEqual(
                macAccessible.pointSize, metrics.scaledValue(for: macSize, compatibleWith: accessible),
                accuracy: 0.5, "\(name) Mac .accessibilityExtraLarge")
            XCTAssertGreaterThan(macAccessible.pointSize, iosAccessible.pointSize, "\(name) Mac stays larger at a11y")

            XCTAssertNotEqual(
                DocsDocumentFont.font(macSpec, design: design, dynamicTypeSize: .large, mac: true),
                DocsDocumentFont.font(iosSpec, design: design, dynamicTypeSize: .large, mac: false),
                "\(name) SwiftUI font distinguishes Mac and iOS")
        }
    }

    /// When Charter is unavailable at runtime, `face` falls back to the system font at the same
    /// point size and keeps bold/italic traits rather than failing.
    func testMissingFamilyFallsBackToSystemFontAtSameSize() {
        let missing = "NonexistentSchriftTestFamily"
        let expectedSystemFamily = UIFont.systemFont(ofSize: DocsTypographySpec.body.size).familyName

        let body = DocsDocumentFont.face(DocsTypographySpec.body, family: missing)
        XCTAssertEqual(body.familyName, expectedSystemFamily)
        XCTAssertEqual(body.pointSize, DocsTypographySpec.body.size)

        let italic = DocsDocumentFont.face(DocsTypographySpec.body, italic: true, family: missing)
        XCTAssertEqual(italic.familyName, expectedSystemFamily)
        XCTAssertEqual(italic.pointSize, DocsTypographySpec.body.size)
        XCTAssertTrue(italic.fontDescriptor.symbolicTraits.contains(.traitItalic))

        let bold = DocsDocumentFont.face(DocsTypographySpec.title1, family: missing)
        XCTAssertEqual(bold.familyName, expectedSystemFamily)
        XCTAssertEqual(bold.pointSize, DocsTypographySpec.title1.size)
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.traitBold))

        let boldItalic = DocsDocumentFont.face(DocsTypographySpec.title1, italic: true, family: missing)
        XCTAssertEqual(boldItalic.familyName, expectedSystemFamily)
        XCTAssertEqual(boldItalic.pointSize, DocsTypographySpec.title1.size)
        XCTAssertTrue(boldItalic.fontDescriptor.symbolicTraits.contains(.traitBold))
        XCTAssertTrue(boldItalic.fontDescriptor.symbolicTraits.contains(.traitItalic))
    }

    /// Numbered-list markers in the native editor use Charter at the requested size (with tabular
    /// figures requested through the descriptor) and fall back to the system font when unavailable.
    func testMonospacedDigitFaceUsesCharterAndFallsBackToSystemFont() {
        let charter = DocsDocumentFont.monospacedDigitFace(ofSize: 20)
        XCTAssertEqual(charter.familyName, "Charter")
        XCTAssertEqual(charter.fontName, "Charter-Roman")
        XCTAssertEqual(charter.pointSize, 20)

        let expectedSystemFamily = UIFont.systemFont(ofSize: 20).familyName
        let fallback = DocsDocumentFont.monospacedDigitFace(ofSize: 20, family: "NonexistentSchriftTestFamily")
        XCTAssertEqual(fallback.familyName, expectedSystemFamily)
        XCTAssertEqual(fallback.pointSize, 20)
    }

    /// With Bold Text on (`legibilityWeight == .bold`), every document face steps one weight
    /// heavier — Charter Roman → Bold, Bold/headings → Black, Italic → BoldItalic, BoldItalic →
    /// BlackItalic, monospaced regular → semibold and bold → heavy — and falls back to Bold when
    /// a family has no Black face.
    func testBoldTextStepsEveryDocumentFaceHeavierAndFallsBackWhenBlackIsMissing() {
        let regular = uiTraitCollection(contentSize: .large, legibilityWeight: .regular)
        let boldText = uiTraitCollection(contentSize: .large, legibilityWeight: .bold)

        let body = DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: boldText)
        XCTAssertEqual(body.fontName, "Charter-Bold")

        let italic = DocsDocumentFont.uiFont(DocsTypographySpec.body, italic: true, compatibleWith: boldText)
        XCTAssertEqual(italic.fontName, "Charter-BoldItalic")

        let expectedBlack = UIFont(name: "Charter-Black", size: 17) != nil ? "Charter-Black" : "Charter-Bold"
        let expectedBlackItalic =
            UIFont(name: "Charter-BlackItalic", size: 17) != nil ? "Charter-BlackItalic" : "Charter-BoldItalic"

        let heading = DocsDocumentFont.uiFont(DocsTypographySpec.title1, compatibleWith: boldText)
        XCTAssertEqual(heading.fontName, expectedBlack)
        let boldRun = DocsDocumentFont.uiFont(DocsTypographySpec.body, bold: true, compatibleWith: boldText)
        XCTAssertEqual(boldRun.fontName, expectedBlack)
        let boldItalic = DocsDocumentFont.uiFont(
            DocsTypographySpec.body, italic: true, bold: true, compatibleWith: boldText)
        XCTAssertEqual(boldItalic.fontName, expectedBlackItalic)

        let regularCode = DocsDocumentFont.uiFont(DocsTypographySpec.code, design: .monospaced, compatibleWith: regular)
        let boldTextCode = DocsDocumentFont.uiFont(
            DocsTypographySpec.code, design: .monospaced, compatibleWith: boldText)
        let regularBoldCode = DocsDocumentFont.uiFont(
            DocsTypographySpec.code, design: .monospaced, bold: true, compatibleWith: regular)
        let boldTextBoldCode = DocsDocumentFont.uiFont(
            DocsTypographySpec.code, design: .monospaced, bold: true, compatibleWith: boldText)
        XCTAssertGreaterThan(fontWeight(boldTextCode), fontWeight(regularCode), "code steps up under Bold Text")
        XCTAssertGreaterThan(fontWeight(boldTextBoldCode), fontWeight(regularBoldCode), "bold code steps up to heavy")

        let digits = DocsDocumentFont.monospacedDigitFace(ofSize: 20, legibilityWeight: .bold)
        XCTAssertEqual(digits.fontName, "Charter-Bold")

        // A family that has Bold but no Black face falls back to Bold rather than losing the family.
        if UIFont(name: "Georgia-Bold", size: 17) != nil, UIFont(name: "Georgia-Black", size: 17) == nil {
            let georgiaBold = DocsDocumentFont.face(
                DocsTypographySpec.title1, legibilityWeight: .bold, family: "Georgia")
            XCTAssertEqual(georgiaBold.fontName, "Georgia-Bold")
        }

        // SwiftUI document fonts distinguish Bold Text for body, heading, and code.
        XCTAssertNotEqual(
            DocsDocumentFont.font(DocsTypographySpec.body, dynamicTypeSize: .large, legibilityWeight: .regular),
            DocsDocumentFont.font(DocsTypographySpec.body, dynamicTypeSize: .large, legibilityWeight: .bold))
        XCTAssertNotEqual(
            DocsDocumentFont.font(DocsTypographySpec.title1, dynamicTypeSize: .large, legibilityWeight: .regular),
            DocsDocumentFont.font(DocsTypographySpec.title1, dynamicTypeSize: .large, legibilityWeight: .bold))
        XCTAssertNotEqual(
            DocsDocumentFont.font(
                DocsTypographySpec.code, design: .monospaced, dynamicTypeSize: .large, legibilityWeight: .regular),
            DocsDocumentFont.font(
                DocsTypographySpec.code, design: .monospaced, dynamicTypeSize: .large, legibilityWeight: .bold))
    }

    private func fontWeight(_ font: UIFont) -> CGFloat {
        let traits = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        return (traits?[.weight] as? CGFloat) ?? 0
    }
}
