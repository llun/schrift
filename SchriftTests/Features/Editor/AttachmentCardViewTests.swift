import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

final class AttachmentCardViewTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/tmp/22222222-2222-4222-8222-222222222222.pdf")
    private let serverOrigin = "https://docs.example.org"

    private func attachment(ext: String, unsafe: Bool = false) throws -> AttachmentDisplay {
        let url =
            "\(serverOrigin)/media/11111111-1111-4111-8111-111111111111/attachments/"
            + "22222222-2222-4222-8222-222222222222\(unsafe ? "-unsafe" : "").\(ext)"
        return try XCTUnwrap(parseAttachmentLink("[f](\(url))", serverOrigin: serverOrigin))
    }

    // MARK: - Online

    /// A missing state reads as downloading because the card's own `.task` is about to start it; showing a
    /// failure there would flash an error the app never encountered. Every other loader state passes through.
    func testOnlineStatesPassThroughAndNoStateYetReadsAsDownloading() {
        XCTAssertEqual(attachmentCardState(loaderState: nil, isOffline: false), .downloading)
        XCTAssertEqual(attachmentCardState(loaderState: .downloading, isOffline: false), .downloading)
        XCTAssertEqual(attachmentCardState(loaderState: .cached(file), isOffline: false), .cached(file))
        XCTAssertEqual(attachmentCardState(loaderState: .failed, isOffline: false), .failed)
    }

    // MARK: - Offline

    /// The point of caching: an attachment downloaded earlier opens in airplane
    /// mode. Offline must never outrank cached bytes.
    func testCachedWinsOverOffline() {
        XCTAssertEqual(attachmentCardState(loaderState: .cached(file), isOffline: true), .cached(file))
    }

    func testOfflineAndUncachedIsItsOwnState() {
        // Not `.failed`: nothing was attempted, so "couldn't download · tap to
        // retry" would be both untrue and useless.
        XCTAssertEqual(attachmentCardState(loaderState: nil, isOffline: true), .offlineAndUncached)
    }

    func testOfflineOutranksAFailureAndAnInFlightDownload() {
        // Going offline mid-download, or after one failed, should say the honest
        // thing rather than keep spinning or keep offering a doomed retry.
        XCTAssertEqual(attachmentCardState(loaderState: .failed, isOffline: true), .offlineAndUncached)
        XCTAssertEqual(attachmentCardState(loaderState: .downloading, isOffline: true), .offlineAndUncached)
    }

    // MARK: - What may be handed to QuickLook

    /// QuickLook renders HTML through WebKit, which fetches remote subresources
    /// — reopening, by another route, exactly the IP/User-Agent/timing
    /// disclosure the origin gate and `imageLoadPolicy` exist to close.
    func testMarkupTypesAreNeverPreviewable() throws {
        for ext in [
            "html", "htm", "xhtml", "xht", "shtml", "svg", "svgz", "xml", "xsl", "xslt",
            "mht", "mhtml", "webarchive", "epub", "webloc", "url", "eml", "emlx", "shtm", "xhtm", "m3u", "m3u8",
        ] {
            XCTAssertFalse(attachmentIsPreviewable(try attachment(ext: ext)), "\(ext) must not be previewable")
        }
    }

    /// Past the named list: whatever the system types as HTML, XML or a playlist is refused too.
    func testTypesThatConformToMarkupOrPlaylistsAreNeverPreviewable() throws {
        for ext in ["rss", "pls"] {
            XCTAssertFalse(attachmentIsPreviewable(try attachment(ext: ext)), "\(ext) must not be previewable")
        }
    }

    func testAnUppercaseMarkupExtensionIsAlsoRefused() throws {
        XCTAssertFalse(attachmentIsPreviewable(try attachment(ext: "HTML")))
        XCTAssertFalse(attachmentIsPreviewable(try attachment(ext: "SVG")))
    }

    /// The rule keys on the extension, not the `-unsafe` flag: a `.docx` sniffs
    /// as `zip` server-side and is flagged routinely, so keying on the flag
    /// would refuse to preview most ordinary Office attachments.
    func testOrdinaryDocumentTypesStayPreviewableIncludingUnsafeKeys() throws {
        for ext in ["pdf", "docx", "xlsx", "pptx", "odt", "png", "jpg", "zip", "txt", "csv"] {
            XCTAssertTrue(attachmentIsPreviewable(try attachment(ext: ext)), "\(ext) must stay previewable")
        }
        XCTAssertTrue(attachmentIsPreviewable(try attachment(ext: "docx", unsafe: true)))
    }

    // MARK: - Title

    func testTitleFallsBackToTheServerFileNameWhenTheLabelIsEmpty() throws {
        let origin = "https://docs.example.org"
        let url =
            "\(origin)/media/11111111-1111-4111-8111-111111111111/attachments/"
            + "22222222-2222-4222-8222-222222222222.pdf"
        let unnamed = try XCTUnwrap(parseAttachmentLink("[](\(url))", serverOrigin: origin))
        let named = try XCTUnwrap(parseAttachmentLink("[Q3 report.pdf](\(url))", serverOrigin: origin))

        XCTAssertEqual(attachmentDisplayTitle(unnamed), "22222222-2222-4222-8222-222222222222.pdf")
        XCTAssertEqual(attachmentDisplayTitle(named), "Q3 report.pdf")
    }

    // MARK: - Typography

    func testInterfaceFontStyleUsesAppChromeFontsWhileDocumentKeepsSerif() {
        XCTAssertEqual(attachmentCardTitleFont(.interface, dynamicTypeSize: .large), DocsFont.body)
        XCTAssertEqual(attachmentCardSubtitleFont(.interface, dynamicTypeSize: .large), DocsFont.footnote)
        XCTAssertEqual(
            attachmentCardTitleFont(.document, dynamicTypeSize: .large),
            DocsDocumentFont.font(DocsTypographySpec.body, dynamicTypeSize: .large))
        XCTAssertEqual(
            attachmentCardSubtitleFont(.document, dynamicTypeSize: .large),
            DocsDocumentFont.font(DocsTypographySpec.footnote, dynamicTypeSize: .large))
        XCTAssertNotEqual(
            attachmentCardTitleFont(.document, dynamicTypeSize: .large),
            attachmentCardTitleFont(.interface, dynamicTypeSize: .large))
    }
}

// MARK: - Preview hand-off

final class AttachmentPreviewActionTests: XCTestCase {
    /// Outside the editor nothing is installed, so a card keeps presenting its own preview.
    func testCardsPresentTheirOwnPreviewUnlessAScreenTakesIt() {
        XCTAssertNil(EnvironmentValues().attachmentPreview)
    }

    /// The editor installs one so the preview is held while its outline is up; the card hands it the URL it
    /// would have previewed.
    @MainActor
    func testTheActionHandsTheURLToTheScreen() {
        let file = URL(fileURLWithPath: "/tmp/22222222-2222-4222-8222-222222222222.pdf")
        let recorder = PreviewRecorder()
        let action = AttachmentPreviewAction { recorder.url = $0 }
        action(file)
        XCTAssertEqual(recorder.url, file)
    }
}

@MainActor
private final class PreviewRecorder {
    var url: URL?
}
