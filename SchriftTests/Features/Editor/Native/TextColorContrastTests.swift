import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Coloured text must stay readable on every theme's page and on its own highlight, in light and
/// dark mode: 4.5:1, WCAG's minimum for text.
@MainActor
final class TextColorContrastTests: XCTestCase {
    func testEveryTextColourIsReadableOnEveryPageAndOwnHighlightLightAndDark() throws {
        for isDark in [false, true] {
            let mode = isDark ? "dark" : "light"
            let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
            for name in NativeMark.colors {
                let inkColor = try XCTUnwrap(AttributedDocumentProjection.textColor(named: name))
                let highlightColor = try XCTUnwrap(AttributedDocumentProjection.backgroundColor(named: name))
                for theme in AppTheme.allCases {
                    let page = DocsPalette(theme: theme, isDark: isDark).surfacePage
                    XCTAssertGreaterThanOrEqual(
                        contrastRatio(try resolvedHex(inkColor, over: page, traits: traits), page), 4.5,
                        "\(name) text on \(theme) \(mode) page")
                    let highlight = try resolvedHex(highlightColor, over: page, traits: traits)
                    XCTAssertGreaterThanOrEqual(
                        contrastRatio(try resolvedHex(inkColor, over: highlight, traits: traits), highlight), 4.5,
                        "\(name) text on its \(theme) \(mode) highlight")
                }
            }
        }
    }

    private func resolvedHex(_ color: UIColor, over background: UInt32, traits: UITraitCollection) throws -> UInt32 {
        let resolved = color.resolvedColor(with: traits)
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        XCTAssertTrue(resolved.getRed(&r, green: &g, blue: &b, alpha: &a))
        let bg = hexColorComponents(background)
        let channels = [
            Double(r) * Double(a) + bg.red * (1 - Double(a)),
            Double(g) * Double(a) + bg.green * (1 - Double(a)),
            Double(b) * Double(a) + bg.blue * (1 - Double(a)),
        ]
        return channels.reduce(UInt32(0)) { $0 << 8 | UInt32((min(max($1, 0), 1) * 255).rounded()) }
    }
}
