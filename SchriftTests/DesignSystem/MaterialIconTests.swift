import CoreText
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

final class MaterialIconTests: XCTestCase {
    func testBundledFontHasAGlyphForEveryIcon() {
        // The font is a subset, so an icon added to the enum without re-subsetting
        // renders as an empty box. Ask the registered font for each glyph.
        guard let font = UIFont(name: MaterialSymbolFont.postScriptName, size: 24) else {
            return XCTFail("Material Symbols font not registered — check UIAppFonts / bundled ttf")
        }
        let ctFont = font as CTFont
        for icon in MaterialIcon.allCases {
            let characters = Array(String(icon.character).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: characters.count)
            XCTAssertTrue(
                CTFontGetGlyphsForCharacters(ctFont, characters, &glyphs, characters.count),
                "\(icon.rawValue) is missing from the bundled font subset")
        }
    }

    func testEveryGlyphHasARenderableScalar() {
        for icon in MaterialIcon.allCases {
            XCTAssertNotNil(Unicode.Scalar(icon.codepoint), "\(icon.rawValue) has an invalid scalar")
        }
    }

    /// A toolbar wraps its circular bezel around the image's own size, so the toolbar glyph is drawn
    /// on a square canvas; the glyph's natural line box is taller than wide and gave an oval.
    func testSquareToolbarImageIsSquareAndTheNaturalOneIsNot() throws {
        let square = try XCTUnwrap(MaterialIcon.share.uiImage(pointSize: 24, square: true))
        let natural = try XCTUnwrap(MaterialIcon.share.uiImage(pointSize: 24))
        XCTAssertNotEqual(natural.size.width, natural.size.height)
        XCTAssertEqual(square.size.width, square.size.height)
        XCTAssertEqual(square.size.height, max(natural.size.width, natural.size.height), "no part of the glyph is cut")
        XCTAssertIdentical(square, MaterialIcon.share.uiImage(pointSize: 24, square: true), "drawn once per size")
    }
}
