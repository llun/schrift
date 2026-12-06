import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class ThemeRenderingTests: XCTestCase {
    private func pixels<V: View>(_ view: V, theme: AppTheme, isDark: Bool) throws -> (CGImage, [UInt8]) {
        let renderer = ImageRenderer(
            content: view.environment(\.docsTheme, theme).environment(\.colorScheme, isDark ? .dark : .light))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage?.cgImage)
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(
            CGContext(
                data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (image, bytes)
    }

    func testTheClosedSwipeMaskMatchesTheActualSidebarSurfaceRatherThanPaintingPageStrips() throws {
        for theme in [AppTheme.mist, .paper] {
            for isDark in [false, true] {
                for role in [DocsCanvasRole.sidebar, .page] {
                    let row = SwipeRevealRow(
                        id: "row", state: .constant(SwipeRevealState<String>()),
                        actions: [SwipeRevealAction(id: "pin", icon: .push_pin, label: "Pin", role: .brand) {}],
                        accessibilityLabel: "Row", onActivate: {}
                    ) {
                        Color.clear.frame(width: 300, height: 60)
                    }
                    .environment(\.docsCanvasRole, role)
                    let (image, bytes) = try pixels(row, theme: theme, isDark: isDark)
                    let offset = ((image.height / 2) * image.width + image.width - 10) * 4
                    let p = DocsPalette(theme: theme, isDark: isDark)
                    let expected = role == .sidebar ? p.surfaceSunken : p.surfacePage
                    XCTAssertEqual(Double(bytes[offset]), Double((expected >> 16) & 0xFF), accuracy: 1)
                    XCTAssertEqual(Double(bytes[offset + 1]), Double((expected >> 8) & 0xFF), accuracy: 1)
                    XCTAssertEqual(Double(bytes[offset + 2]), Double(expected & 0xFF), accuracy: 1)
                }
            }
        }
    }
}
