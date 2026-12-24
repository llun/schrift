import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Coloured text must stay readable on every theme's dark page: 4.5:1, WCAG's minimum for text.
@MainActor
final class TextColorContrastTests: XCTestCase {
    func testEveryTextColourIsReadableOnADarkPage() throws {
        for name in NativeMark.colors {
            let color = try XCTUnwrap(AttributedDocumentProjection.textColor(named: name))
                .resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
            var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
            XCTAssertTrue(color.getRed(&red, green: &green, blue: &blue, alpha: nil))
            let ink = [red, green, blue].reduce(UInt32(0)) { $0 << 8 | UInt32(($1 * 255).rounded()) }
            for theme in AppTheme.allCases {
                let page = DocsPalette(theme: theme, isDark: true).surfacePage
                XCTAssertGreaterThanOrEqual(contrastRatio(ink, page), 4.5, "\(name) on \(theme)")
            }
        }
    }
}
