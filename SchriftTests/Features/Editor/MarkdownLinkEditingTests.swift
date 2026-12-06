import XCTest

@testable import Schrift
@testable import SchriftCore

final class MarkdownLinkEditingTests: XCTestCase {

    // MARK: - URL sanitizing

    func testAcceptsTheAllowedSchemes() {
        XCTAssertEqual(sanitizedLinkURL("https://x.dev/a"), "https://x.dev/a")
        XCTAssertEqual(sanitizedLinkURL("http://x.dev"), "http://x.dev")
        XCTAssertEqual(sanitizedLinkURL("mailto:a@b.dev"), "mailto:a@b.dev")
        XCTAssertEqual(sanitizedLinkURL("tel:+15551234"), "tel:+15551234")
    }

    func testPrependsHTTPSToASchemelessInput() {
        XCTAssertEqual(sanitizedLinkURL("x.dev/a"), "https://x.dev/a")
        XCTAssertEqual(sanitizedLinkURL("  x.dev  "), "https://x.dev")
    }

    func testRejectsDangerousSchemes() {
        XCTAssertNil(sanitizedLinkURL("javascript:alert"))
        XCTAssertNil(sanitizedLinkURL("JavaScript:alert"))
        XCTAssertNil(sanitizedLinkURL("data:text/html;base64,abc"))
        XCTAssertNil(sanitizedLinkURL("file:///etc/passwd"))
    }

    /// `InlineMarkdown.matchLink` ends the destination at the first `)` and never
    /// unescapes it, so no parenthesised URL survives the round trip. Rejecting
    /// is the only option that cannot save a mangled link.
    func testRejectsParenthesesBecauseTheyWouldTruncateOnSave() {
        XCTAssertNil(sanitizedLinkURL("https://x.dev/a(1)"))
        XCTAssertNil(sanitizedLinkURL("https://x.dev/a)b"))
    }

    func testRejectsBackslashesBecauseTheyWouldSwallowTheClosingParen() {
        XCTAssertNil(sanitizedLinkURL("https://x.dev/a\\"))
    }

    func testRejectsWhitespaceAndEmptyInput() {
        XCTAssertNil(sanitizedLinkURL(""))
        XCTAssertNil(sanitizedLinkURL("   "))
        XCTAssertNil(sanitizedLinkURL("https://x.dev/a b"))
        XCTAssertNil(sanitizedLinkURL("https://x.dev/a\nb"))
    }

    func testRejectsASchemeWithNoHost() {
        XCTAssertNil(sanitizedLinkURL("https://"))
    }

    /// Everything `sanitizedLinkURL` accepts must survive being written into a
    /// link and read back by the save parser, byte for byte.
    func testEverySanitizedURLRoundTripsThroughTheSaveParser() throws {
        let inputs = ["https://x.dev/a", "http://x.dev", "mailto:a@b.dev", "tel:+15551234", "x.dev/a?q=1#f"]
        for input in inputs {
            let url = try XCTUnwrap(sanitizedLinkURL(input), input)
            let span = try XCTUnwrap(InlineMarkdown.layout(of: "[L](\(url))").links.first, input)
            XCTAssertEqual(span.url, url, "url mangled for \(input)")
            XCTAssertEqual(span.label, "L", "label mangled for \(input)")
        }
    }
}
