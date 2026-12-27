import SwiftUI
import XCTest

@testable import Schrift

@MainActor
final class MaterialSymbolTests: XCTestCase {
    /// A symbol grows with the text size; a frame that does not must never cut the glyph off.
    func testAGlyphLargerThanItsFrameIsDrawnWhole() async throws {
        for icon in [MaterialIcon.schedule, .chevron_right] {
            // The first drawing on a cold simulator can come out blank, before the icon font is ready.
            var whole = 0
            await waitUntil {
                whole = (try? ink { MaterialSymbol(icon, size: 20) }) ?? 0
                return whole > 0
            }
            let framed = try ink { MaterialSymbol(icon, size: 20).frame(width: 16, height: 22) }
            XCTAssertGreaterThan(whole, 0)
            XCTAssertEqual(framed, whole, accuracy: whole / 50, "\(icon) is cut off by its frame")
        }
    }

    /// How much of the view is painted: the sum of its pixels' opacity at accessibility size 3.
    private func ink<Content: View>(@ViewBuilder _ content: () -> Content) throws -> Int {
        let renderer = ImageRenderer(
            content: content().frame(width: 100, height: 100).dynamicTypeSize(.accessibility3))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.cgImage)
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(
            CGContext(
                data: &data, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 3, to: data.count, by: 4).reduce(0) { $0 + Int(data[$1]) }
    }
}
