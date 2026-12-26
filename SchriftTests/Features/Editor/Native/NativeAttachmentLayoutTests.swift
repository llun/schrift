import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// PR06e: every block the native editor does not author yet is one
/// attachment character with a bounded, read-only preview. The S2 sizing fix
/// (paragraph min = max line height = attachment height = the view's
/// intrinsic size) holds before and after an image loads and across width and
/// Dynamic Type changes; only attachments near the viewport are realised; the
/// classic external-image rule (tap to load) holds; nothing writes Yjs.
@MainActor
final class NativeAttachmentLayoutTests: NativeEditingTestCase {
    private static let origin = "https://example.test"
    private var cleanup: [URL] = []

    override func tearDown() async throws {
        for url in cleanup { try? FileManager.default.removeItem(at: url) }
        cleanup = []
        try await super.tearDown()
    }

    // MARK: - Fixtures

    /// An XML subtree the block encoder cannot spell (a table, a column list).
    private indirect enum XNode {
        case element(String, [(String, YAnyValue)], [XNode])
        case text(String)
    }

    private func block(_ node: String, _ id: String, _ props: [(key: String, value: YAnyValue)] = [], text: String = "")
        -> BlockNoteBlock
    {
        BlockNoteBlock(node: node, props: props, runs: text.isEmpty ? [] : [InlineRun(text)], id: id)
    }

    private func image(_ id: String, url: String, caption: String = "", previewWidth: YAnyValue = .undefined)
        -> BlockNoteBlock
    {
        block(
            "image", id,
            [
                ("backgroundColor", .string("default")), ("caption", .string(caption)), ("name", .string("photo.png")),
                ("previewWidth", previewWidth), ("showPreview", .bool(true)), ("textAlignment", .string("left")),
                ("url", .string(url)),
            ])
    }

    private func media(_ node: String, _ id: String, name: String) -> BlockNoteBlock {
        block(
            node, id,
            [
                ("backgroundColor", .string("default")), ("caption", .string("")), ("name", .string(name)),
                ("url", .string("\(Self.origin)/media/\(name)")),
            ])
    }

    private func container(_ id: String, _ element: XNode) -> XNode {
        .element("blockContainer", [("id", .string(id))], [element])
    }

    private func table(_ rows: [[String]]) -> XNode {
        let cellProps: [(String, YAnyValue)] = [
            ("backgroundColor", .string("default")), ("colspan", .int(1)), ("rowspan", .int(1)),
            ("textAlignment", .string("left")), ("textColor", .string("default")),
        ]
        return .element(
            "table", [("textColor", .string("default"))],
            rows.enumerated().map { index, row in
                .element(
                    "tableRow", [],
                    row.map {
                        .element(
                            index == 0 ? "tableHeader" : "tableCell", cellProps,
                            [.element("tableParagraph", [], [.text($0)])])
                    })
            })
    }

    private func columns(_ id: String, _ columns: [[String]]) -> XNode {
        .element(
            "columnList", [("id", .string(id))],
            columns.enumerated().map { index, lines in
                .element(
                    "column", [("id", .string("\(id)-c\(index)")), ("width", .int(1))],
                    lines.enumerated().map { line, text in
                        container(
                            "\(id)-c\(index)-\(line)",
                            .element("paragraph", Self.paragraphProps.map { ($0.key, $0.value) }, [.text(text)]))
                    })
            })
    }

    /// `blocks`, then each node inserted into the root group after the block `after`.
    private func state(_ blocks: [BlockNoteBlock], inserting nodes: [(after: String, node: XNode)] = []) throws -> Data
    {
        let doc = YDoc(clientID: 2, gc: true)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(BlockNoteYjs.encode(blocks, clientID: Self.seedClientID)))
        let root = try XCTUnwrap(doc.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content else {
            throw XCTSkip("no root group")
        }
        try doc.transact { tx in
            for (after, node) in nodes {
                let left = YBlockProjection.children(of: group, includeFormats: false).first { item in
                    guard case .type(let type) = item.content, case .any(let values)? = type.map["id"]?.content
                    else { return false }
                    return values.first == .string(after)
                }
                try insert(node, into: group, after: left, tx)
            }
        }
        return try YStateEncoder.encodeStateAsUpdate(doc)
    }

    @discardableResult
    private func insert(_ node: XNode, into parent: YType, after left: YItem?, _ tx: YTransaction) throws -> YItem? {
        switch node {
        case .element(let name, let attributes, let children):
            let type = YType(typeRef: .xmlElement(nodeName: name))
            let item = try YWrite.insertAfter(tx, into: parent, after: left, [.type(type)])
            var last: YItem?
            for child in children { last = try insert(child, into: type, after: last, tx) }
            for (key, value) in attributes { try YWrite.mapSet(tx, on: type, key: key, .any([value])) }
            return item
        case .text(let string):
            let text = YType(typeRef: .xmlText)
            let item = try YWrite.insertAfter(tx, into: parent, after: left, [.type(text)])
            if !string.isEmpty { try text.insert(0, string, nil) }
            return item
        }
    }

    /// One block of every family the native editor previews.
    private func everyFamily() throws -> Data {
        let rows = (0..<8).map { row in (0..<6).map { column in row == 0 ? "H\(column)" : "r\(row)c\(column)" } }
        return try state(
            [
                paragraph("intro", "Intro paragraph"),
                image("img", url: "\(Self.origin)/media/photo.png", caption: "A red flower"),
                media("video", "vid", name: "clip.mp4"),
                media("audio", "aud", name: "roar.mp3"),
                media("file", "fil", name: "notes.txt"),
                media("pdf", "doc", name: "paper.pdf"),
                block("mathBlock", "math", text: "\\int_0^1 x^2 \\, dx"),
                block("diagram", "diag", text: "graph TD\n  A --> B\n  B --> C\n  C --> D\n  D --> E\n  E --> F"),
                block("customWidget", "widget", text: "Custom content"),
                paragraph("outro", "Outro paragraph"),
            ],
            inserting: [
                (after: "fil", node: container("tbl", table(rows))),
                (after: "tbl", node: columns("cols", [["Left one", "Left two"], ["Right one"]])),
            ])
    }

    @discardableResult
    private func host(_ view: NativeTextView, width: CGFloat = 390, height: CGFloat = 2_400) throws -> UIWindow {
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
        view.frame = window.bounds
        window.addSubview(view)
        window.isHidden = false
        view.layoutIfNeeded()
        return window
    }

    private func attachment(_ session: NativeEditorSession, _ id: String) throws -> NativeBlockAttachment {
        let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: id))
        return try XCTUnwrap(
            session.textView.textStorage.attribute(.attachment, at: entry.range.location, effectiveRange: nil)
                as? NativeBlockAttachment, "\(id) is an attachment")
    }

    /// The footnote line an image's caption adds under its picture.
    private func captionLine(_ traits: UITraitCollection) -> CGFloat {
        NativeAttachmentLayout.lineGap
            + NativeAttachmentLayout.line(NativeAttachmentLayout.detailFont(traits))
    }

    private func realized(_ session: NativeEditorSession, _ id: String) -> NativeAttachmentView? {
        session.textView.blockControls.visibleAttachmentViews.first { $0.content.blockID == id }
    }

    /// The laid-out fragment holding the block's attachment, in text-view coordinates.
    private func fragmentFrame(_ session: NativeEditorSession, _ id: String) throws -> CGRect {
        let view = session.textView
        let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: id))
        let layout = try XCTUnwrap(view.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: entry.range.location))
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: location))
        return fragment.layoutFragmentFrame.offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
    }

    private final class FetchLog {
        var urls: [URL] = []
    }

    @MainActor
    private final class FetchGate {
        var started = false
        var continuation: CheckedContinuation<Data, Error>?
    }

    /// A loader whose transport is this closure: no request leaves the test.
    private func loader(
        _ log: FetchLog, data: Data = testPNGData(width: 400, height: 200),
        decodedCache: NSCache<NSURL, UIImage>? = nil,
        fetch: (@MainActor @Sendable (URL) async throws -> Data)? = nil
    ) -> ImageLoader {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        cleanup.append(directory)
        nonisolated(unsafe) let log = log
        return ImageLoader(
            scopeProvider: { ImageCacheScope(serverOrigin: Self.origin, sessionID: "native-attachments") },
            cache: ImageCacheStore(directory: directory),
            decodedCache: decodedCache,
            fetch: { url, _ in
                log.urls.append(url)
                if let fetch { return try await fetch(url) }
                return data
            }, cookieProvider: { _ in [] })
    }

    /// Every attachment in storage: its paragraph's line height is its
    /// height, and a realised view's intrinsic size is its bounds' size.
    private func assertS2Consistent(
        _ session: NativeEditorSession, file: StaticString = #filePath, line: UInt = #line
    ) {
        let storage = session.textView.textStorage
        var count = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let attachment = value as? NativeBlockAttachment else { return }
            count += 1
            let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let content = attachment.content
            XCTAssertEqual(style?.minimumLineHeight, content.lineHeight, file: file, line: line)
            XCTAssertEqual(style?.maximumLineHeight, content.lineHeight, file: file, line: line)
            XCTAssertEqual(content.lineHeight, content.size.height + content.descent, file: file, line: line)
            XCTAssertEqual(
                attachment.bounds, .zero, "bounds would make TextKit draw a file icon", file: file, line: line)
            if let view = realized(session, content.blockID) {
                XCTAssertEqual(view.intrinsicContentSize, content.size, file: file, line: line)
                XCTAssertEqual(
                    view.bounds.size, content.size, "TextKit sized the view as reported", file: file, line: line)
                XCTAssertEqual(view.content, content, "a stale view would mis-size", file: file, line: line)
            }
        }
        XCTAssertGreaterThan(count, 0, file: file, line: line)
        let fresh = AttributedDocumentProjection.attributedString(
            blocks: session.surface.blocks, traits: session.surface.traits, labels: session.surface.labels,
            geometry: session.surface.attachmentGeometry)
        XCTAssertTrue(storage.isEqual(to: fresh), "storage equals the projection", file: file, line: line)
    }

    private func journalCount(_ harness: Harness) throws -> Int {
        try XCTUnwrap(harness.store.restore(for: harness.scope)).manifest.journal.count
    }

    // MARK: - Every family

    func testEveryFamilyRendersABoundedReadOnlyPreview() async throws {
        let harness = try await makeHarness(state: everyFamily())
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try host(harness.view)
        defer { window.isHidden = true }

        func preview(_ id: String) throws -> NativeBlockPreview { try attachment(session, id).content.preview }
        XCTAssertEqual(
            try preview("img"),
            .image(
                url: "\(Self.origin)/media/photo.png", alt: "A red flower", caption: "A red flower",
                previewWidth: nil))
        XCTAssertEqual(
            try preview("vid"),
            .video(url: "\(Self.origin)/media/clip.mp4", label: "clip.mp4", caption: "", previewWidth: nil))
        XCTAssertEqual(
            try preview("aud"),
            .file(node: "audio", name: "roar.mp3", url: "\(Self.origin)/media/roar.mp3", caption: ""))
        XCTAssertEqual(
            try preview("fil"),
            .file(node: "file", name: "notes.txt", url: "\(Self.origin)/media/notes.txt", caption: ""))
        XCTAssertEqual(
            try preview("doc"),
            .file(node: "pdf", name: "paper.pdf", url: "\(Self.origin)/media/paper.pdf", caption: ""))
        guard case .table(let cells, let rows, let columns) = try preview("tbl") else {
            return XCTFail("the table previews as a table")
        }
        XCTAssertEqual(rows, 8)
        XCTAssertEqual(columns, 6)
        XCTAssertEqual(cells.count, NativeBlockPreview.Limits.maxRows, "rows are bounded")
        XCTAssertTrue(cells.allSatisfy { $0.count == NativeBlockPreview.Limits.maxColumns }, "columns are bounded")
        XCTAssertEqual(cells[0], ["H0", "H1", "H2", "H3"])
        XCTAssertEqual(cells[1], ["r1c0", "r1c1", "r1c2", "r1c3"])
        XCTAssertEqual(
            try preview("cols"),
            .columns(
                [
                    [.init(node: "paragraph", text: "Left one"), .init(node: "paragraph", text: "Left two")],
                    [.init(node: "paragraph", text: "Right one")],
                ], columnCount: 2))
        XCTAssertEqual(try preview("math"), .source(node: "mathBlock", lines: ["\\int_0^1 x^2 \\, dx"], lineCount: 1))
        XCTAssertEqual(
            try preview("diag"),
            .source(node: "diagram", lines: ["graph TD", "  A --> B", "  B --> C", "  C --> D"], lineCount: 6),
            "source summaries are bounded")
        XCTAssertEqual(try preview("widget"), .preserved(node: "customWidget", summary: "Custom content"))

        // One attachment character per preview block, read-only and realised as our view.
        for id in ["img", "vid", "aud", "fil", "doc", "tbl", "cols", "math", "diag", "widget"] {
            let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: id))
            XCTAssertEqual(entry.range.length, 2, "\(id): the attachment and its separator")
            XCTAssertEqual(
                (harness.view.textStorage.string as NSString).substring(with: entry.textRange),
                AttributedDocumentProjection.attachmentCharacter)
            let view = try XCTUnwrap(realized(session, id), "\(id) is realised as a preview view, not a file icon")
            XCTAssertEqual(view.bounds.size, try attachment(session, id).content.size, id)
            XCTAssertLessThanOrEqual(view.bounds.height, NativeAttachmentLayout.maxImageHeight, id)
        }
        // The table shows its bounded grid and the "… more" row.
        let tableView = try XCTUnwrap(realized(session, "tbl"))
        let texts = labels(in: tableView)
        XCTAssertTrue(texts.contains("H0"))
        XCTAssertTrue(texts.contains("r5c3"))
        XCTAssertFalse(texts.contains("r6c0"), "rows past the bound are not shown")
        XCTAssertFalse(texts.contains("H4"), "columns past the bound are not shown")
        XCTAssertTrue(texts.contains("… more"))
        assertS2Consistent(session)
        try await assertConsistent(harness, localCommands: 0)
    }

    private func labels(in view: UIView) -> [String] {
        var result: [String] = []
        var queue = view.subviews
        while let next = queue.popLast() {
            if let label = next as? UILabel, let text = label.text { result.append(text) }
            queue += next.subviews
        }
        return result
    }

    /// A range command that touches a preview is refused before any write.
    func testRangeCommandsAcrossAPreviewAreStillRefused() async throws {
        let harness = try await makeHarness(state: everyFamily())
        addTeardownBlock { await harness.close() }
        try select(harness, from: ("intro", 2), to: ("vid", 0))
        let replaced = await harness.run { harness.input.replace(range: harness.view.selectedRange, with: "x") }
        XCTAssertFalse(replaced)
        XCTAssertEqual(harness.input.noticeKey, .native_editor_range_unavailable)
        XCTAssertTrue(harness.log.commands.isEmpty)
        XCTAssertEqual(try journalCount(harness), 0)
    }

    // MARK: - S2 sizing

    /// The line is exactly the attachment: the fragment's first line is the
    /// attachment's height, the view sits inside its fragment (no overlap with
    /// the paragraph above), and the view's intrinsic size is its bounds.
    func testAttachmentLineHeightBoundsAndViewAgree() async throws {
        let harness = try await makeHarness(state: everyFamily())
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try host(harness.view)
        defer { window.isHidden = true }
        assertS2Consistent(session)
        for id in ["img", "vid", "tbl", "cols", "diag", "widget"] {
            let attachment = try attachment(session, id)
            let frame = try fragmentFrame(session, id)
            let view = try XCTUnwrap(realized(session, id))
            let rect = view.convert(view.bounds, to: harness.view)
            let lineHeight = attachment.content.lineHeight
            XCTAssertGreaterThanOrEqual(rect.minY, frame.minY - 0.5, "\(id) does not overlap the block above")
            XCTAssertLessThanOrEqual(rect.maxY, frame.minY + lineHeight + 0.5, "\(id) stays inside its line")
            XCTAssertEqual(
                frame.height, lineHeight + DocsSpacing.spaceSM, accuracy: 0.5,
                "\(id): the line is the paragraph style's height, plus the paragraph spacing")
        }
        if let contentStorage = harness.view.textLayoutManager?.textContentManager as? NSTextContentStorage {
            for id in ["img", "tbl", "cols", "outro"] {
                let range = try XCTUnwrap(session.surface.rangeIndex.entry(for: id)).range
                XCTAssertNil(
                    harness.view.blockControls.textContentStorage(contentStorage, textParagraphWith: range),
                    "\(id) is not a document-ending placeholder")
            }
        }
    }

    /// Nothing is cut off without saying so: a column with more blocks than the card shows ends in
    /// "… more", and a long source line is cut at its end instead of wrapping out of the card.
    func testCardsSayWhenTheyShowOnlyPart() async throws {
        let long = String(repeating: "a_{i} + ", count: 30)
        let harness = try await makeHarness(
            state: try state(
                [paragraph("intro", "Intro"), block("mathBlock", "math", text: "\(long)\n\n\(long)")],
                inserting: [
                    (after: "intro", node: columns("cols", [["One", "Two", "Three", "Four", "Five"], ["Only"]]))
                ]))
        addTeardownBlock { await harness.close() }
        let window = try host(harness.view)
        defer { window.isHidden = true }
        func labels(in view: UIView) -> [UILabel] {
            view.subviews.flatMap { ($0 as? UILabel).map { [$0] } ?? labels(in: $0) }
        }
        let more = harness.session.surface.labels.tableMore
        let columnsCard = try XCTUnwrap(realized(harness.session, "cols"))
        XCTAssertEqual(labels(in: columnsCard).compactMap(\.text), ["One", "Two", "Three", more, "Only"])
        XCTAssertTrue(try XCTUnwrap(columnsCard.accessibilityValue).contains(more))

        let math = try XCTUnwrap(realized(harness.session, "math"))
        math.layoutIfNeeded()
        let lines = labels(in: math)
        XCTAssertEqual(lines.count, 4, "the heading and three source lines, the blank one included")
        for line in lines {
            XCTAssertEqual(line.numberOfLines, 1)
            XCTAssertTrue(math.bounds.insetBy(dx: 0, dy: -0.5).contains(line.convert(line.bounds, to: math)))
        }
    }

    /// An image download refreshes its card's height immediately to the decoded
    /// aspect ratio (S2-consistent), shifts blocks below without moving
    /// `contentOffset`, writes zero Yjs/journal entries, never enters a reload
    /// loop, and keeps updating cleanly across width changes.
    func testImageLoadRefreshesHeightImmediatelyAndAppliesAcrossWidths() async throws {
        let harness = try await makeHarness(state: everyFamily())
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let log = FetchLog()
        harness.view.blockControls.images = loader(log)
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 900)
        defer { window.isHidden = true }

        // "img" has a caption, which is the footnote line under its picture.
        let caption = captionLine(session.surface.traits)
        let before = try attachment(session, "img")
        XCTAssertEqual(
            before.content.size.height, NativeAttachmentLayout.placeholderImageHeight + caption,
            "no ratio known yet, the caption already counted")
        let view = try XCTUnwrap(realized(session, "img"))
        let below = try fragmentFrame(session, "vid")
        let offset = harness.view.contentOffset
        await view.loadTask?.value
        harness.view.layoutIfNeeded()

        let usable = session.surface.attachmentGeometry.usableWidth
        let expectedHeight = ceil(usable / 2) + caption
        XCTAssertEqual(log.urls, [URL(string: "\(Self.origin)/media/photo.png")!], "same origin loads on render")
        let refreshedAttachment = try attachment(session, "img")
        XCTAssertEqual(refreshedAttachment.content.size.width, usable)
        XCTAssertEqual(refreshedAttachment.content.size.height, expectedHeight)
        let refreshedView = try XCTUnwrap(realized(session, "img"))
        XCTAssertNotNil(refreshedView.imageView?.image)
        XCTAssertEqual(refreshedView.intrinsicContentSize, refreshedAttachment.content.size)
        XCTAssertEqual(refreshedView.bounds.size, refreshedAttachment.content.size)
        XCTAssertNil(refreshedView.loadTask, "no second fetch after restyle")
        XCTAssertEqual(log.urls.count, 1, "no reload loop")
        XCTAssertEqual(
            try fragmentFrame(session, "vid").minY - below.minY,
            expectedHeight - (NativeAttachmentLayout.placeholderImageHeight + caption),
            accuracy: 0.5,
            "the block below shifts by the exact height delta")
        XCTAssertEqual(harness.view.contentOffset, offset, "visible card expands in place")
        assertS2Consistent(session)

        // Rotation / split view: the cached ratio (2:1) sizes the new width too.
        harness.view.frame.size.width = 320
        harness.view.layoutIfNeeded()
        let usable320 =
            320 - harness.view.textContainerInset.left - harness.view.textContainerInset.right
            - 2 * harness.view.textContainer.lineFragmentPadding
        XCTAssertEqual(session.surface.attachmentGeometry.width, usable320.rounded(.down))
        let after = try attachment(session, "img")
        XCTAssertEqual(after.content.size.width, usable320.rounded(.down))
        XCTAssertEqual(after.content.size.height, ceil(usable320.rounded(.down) / 2) + caption)
        XCTAssertEqual(log.urls.count, 1, "width change reuses cache without refetch")
        assertS2Consistent(session)
        try await assertConsistent(harness, localCommands: 0)
        XCTAssertEqual(try journalCount(harness), 0)
    }

    /// `previewWidth` caps the image box; the ratio gives its height.
    func testPreviewWidthAndRatioGiveTheHeight() throws {
        let block = BlockSnapshot(
            id: "i", node: "image", props: [], runs: [],
            preview: .image(url: "https://example.test/a.png", alt: "", caption: "", previewWidth: 200))
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        var geometry = NativeAttachmentGeometry(width: 350)
        let placeholder = AttributedDocumentProjection.attachment(
            for: block, traits: traits, labels: NativeEditorLabels(), geometry: geometry)
        XCTAssertEqual(placeholder.content.size.height, NativeAttachmentLayout.placeholderImageHeight)
        geometry.aspectRatios["https://example.test/a.png"] = 4.0 / 3.0
        let sized = AttributedDocumentProjection.attachment(
            for: block, traits: traits, labels: NativeEditorLabels(), geometry: geometry)
        XCTAssertEqual(sized.content.size.height, 150, "200 wide at 4:3")
        geometry.aspectRatios["https://example.test/a.png"] = 0.01
        let tall = AttributedDocumentProjection.attachment(
            for: block, traits: traits, labels: NativeEditorLabels(), geometry: geometry)
        XCTAssertEqual(tall.content.size.height, NativeAttachmentLayout.maxImageHeight, "bounded")
    }

    /// Dynamic Type restyles every card to its new size, consistently.
    func testDynamicTypeKeepsBoundsAndLineHeightsConsistent() async throws {
        let harness = try await makeHarness(state: everyFamily())
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let small = try attachment(session, "aud").content.size.height
        session.surface.updatePresentation(
            traits: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge),
            labels: session.surface.labels)
        harness.view.layoutIfNeeded()
        XCTAssertGreaterThan(try attachment(session, "aud").content.size.height, small)
        assertS2Consistent(session)
        try await assertConsistent(harness, localCommands: 0)
    }

    // MARK: - Privacy

    /// The classic rule: an external image issues no request until the
    /// reader taps "External image · tap to load".
    func testExternalImageWaitsForATap() async throws {
        let url = "https://elsewhere.example/cat.png"
        let harness = try await makeHarness([paragraph("p", "Before"), image("ext", url: url, caption: "A cat")])
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        harness.view.blockControls.images = loader(log)
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let view = try XCTUnwrap(realized(harness.session, "ext"))
        await view.loadTask?.value

        XCTAssertTrue(log.urls.isEmpty, "no request to an external host before consent")
        let button = try XCTUnwrap(view.loadButton)
        XCTAssertEqual(button.configuration?.title, "External image · tap to load")
        XCTAssertEqual(view.accessibilityLabel, "Image: A cat")
        XCTAssertEqual(view.accessibilityValue, "External image from elsewhere.example. Tap to load.")
        XCTAssertTrue(view.accessibilityTraits.contains(.button))
        let size = view.intrinsicContentSize

        button.sendActions(for: .primaryActionTriggered)
        await view.loadTask?.value
        harness.view.layoutIfNeeded()
        XCTAssertEqual(log.urls, [URL(string: url)!], "one request, after the tap")
        let refreshed = try XCTUnwrap(realized(harness.session, "ext"))
        XCTAssertNotNil(refreshed.imageView?.image)
        XCTAssertNil(refreshed.loadButton)
        XCTAssertTrue(harness.view.blockControls.isExternalMediaApproved(url))
        // The picture, and its caption's line under it.
        let traits = harness.view.traitCollection
        let expectedHeight =
            ceil(harness.session.surface.attachmentGeometry.usableWidth / 2) + NativeAttachmentLayout.lineGap
            + NativeAttachmentLayout.line(NativeAttachmentLayout.detailFont(traits))
        XCTAssertNotEqual(size.height, expectedHeight)
        XCTAssertEqual(refreshed.intrinsicContentSize.height, expectedHeight)
        XCTAssertEqual(try attachment(harness.session, "ext").content.size.height, expectedHeight)
        XCTAssertEqual(log.urls.count, 1, "no reload loop after restyle")
        assertS2Consistent(harness.session)
        try await assertConsistent(harness, localCommands: 0)
        XCTAssertEqual(try journalCount(harness), 0)
    }

    /// Consented external URLs survive attachment restyles and `NSCache` eviction
    /// in the same view session, and clear when `serverOrigin` or `images` changes.
    func testExternalImageConsentSurvivesCacheEvictionAndClearsOnSessionChange() async throws {
        let url = "https://elsewhere.example/cat.png"
        let harness = try await makeHarness([paragraph("p", "Before"), image("ext", url: url, caption: "A cat")])
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let decodedCache = NSCache<NSURL, UIImage>()
        harness.view.blockControls.images = loader(log, decodedCache: decodedCache)
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let initial = try XCTUnwrap(realized(harness.session, "ext"))
        await initial.loadTask?.value
        let button = try XCTUnwrap(initial.loadButton)
        button.sendActions(for: .primaryActionTriggered)
        await initial.loadTask?.value
        harness.view.layoutIfNeeded()
        XCTAssertEqual(log.urls.count, 1)

        // Evict decoded bitmap and force a new view via width change: stays approved, hits disk cache.
        decodedCache.removeAllObjects()
        harness.view.frame.size.width = 320
        harness.view.layoutIfNeeded()
        let remounted = try XCTUnwrap(realized(harness.session, "ext"))
        await remounted.loadTask?.value
        harness.view.layoutIfNeeded()
        XCTAssertTrue(harness.view.blockControls.isExternalMediaApproved(url))
        XCTAssertNil(remounted.loadButton)
        XCTAssertNotNil(remounted.imageView?.image)
        XCTAssertEqual(log.urls.count, 1, "disk cache satisfies re-decode without network")

        // Changing serverOrigin or loader clears retained consent.
        harness.view.blockControls.serverOrigin = "https://other.example"
        XCTAssertFalse(harness.view.blockControls.isExternalMediaApproved(url))
    }

    /// While IME composition holds storage (`holdsComposition == true`), an image
    /// load defers height restyling until composition ends, never cancelling marked text.
    func testImageLoadDefersHeightRefreshDuringIMEComposition() async throws {
        let url = "\(Self.origin)/media/ime.png"
        let harness = try await makeHarness([paragraph("p", "Hi"), image("img", url: url)])
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let gate = FetchGate()
        harness.view.blockControls.images = loader(log) { _ in
            gate.started = true
            return try await withCheckedThrowingContinuation { continuation in
                gate.continuation = continuation
            }
        }
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view)
        defer { window.isHidden = true }
        await waitUntil { gate.started }

        // Begin IME composition in the paragraph before the image finishes decoding.
        harness.view.selectedRange = NSRange(location: 2, length: 0)
        harness.view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertNotNil(harness.view.markedTextRange)

        gate.continuation?.resume(returning: testPNGData(width: 400, height: 200))
        let view = try XCTUnwrap(realized(harness.session, "img"))
        await view.loadTask?.value
        harness.view.layoutIfNeeded()

        XCTAssertNotNil(harness.view.markedTextRange, "image decode must not cancel marked text")
        XCTAssertNil(harness.session.surface.attachmentGeometry.aspectRatios[url])
        var composingAttachment: NativeBlockAttachment?
        harness.view.textStorage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: harness.view.textStorage.length)
        ) { value, _, stop in
            if let found = value as? NativeBlockAttachment, found.content.blockID == "img" {
                composingAttachment = found
                stop.pointee = true
            }
        }
        XCTAssertEqual(
            composingAttachment?.content.size.height,
            NativeAttachmentLayout.placeholderImageHeight,
            "storage restyle stays deferred while composing")

        // Commit composition: deferred height refresh runs right after composition releases.
        harness.view.unmarkText()
        await harness.settle()
        harness.view.layoutIfNeeded()
        let expectedHeight = ceil(harness.session.surface.attachmentGeometry.usableWidth / 2)
        XCTAssertEqual(try attachment(harness.session, "img").content.size.height, expectedHeight)
        XCTAssertEqual(try block(harness.session, "p").runs.map(\.text).joined(), "Hiか")
        assertS2Consistent(harness.session)
        try await assertConsistent(harness, localCommands: 1)
    }

    /// An off-screen image strictly above the visible viewport compensates
    /// `contentOffset.y` by `(newLineHeight - oldLineHeight)` so visible reading
    /// content stays anchored in place.
    func testAboveViewportImageLoadCompensatesScrollOffset() async throws {
        var docBlocks: [BlockNoteBlock] = [image("imgTop", url: "\(Self.origin)/media/top.png")]
        for index in 0..<30 {
            docBlocks.append(paragraph("p\(index)", "Paragraph \(index) with enough text for stable layout"))
        }
        let harness = try await makeHarness(docBlocks)
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let gate = FetchGate()
        harness.view.blockControls.images = loader(log) { _ in
            gate.started = true
            return try await withCheckedThrowingContinuation { continuation in
                gate.continuation = continuation
            }
        }
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 400)
        defer { window.isHidden = true }
        await waitUntil { gate.started }

        let oldAttachment = try attachment(harness.session, "imgTop")
        let topView = try XCTUnwrap(realized(harness.session, "imgTop"))

        // Scroll down so imgTop lies strictly above the viewport while p6 is visible inside it.
        harness.view.contentOffset = CGPoint(x: 0, y: 240)
        harness.view.layoutIfNeeded()
        let anchorID = "p6"
        let anchorBefore = try fragmentFrame(harness.session, anchorID)
        let screenYBefore = anchorBefore.minY - harness.view.contentOffset.y
        let offsetBefore = harness.view.contentOffset.y

        // Tall portrait image (200x400 -> ratio 0.5 -> height capped at maxImageHeight = 640).
        gate.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        await topView.loadTask?.value
        harness.view.layoutIfNeeded()

        let newAttachment = try attachment(harness.session, "imgTop")
        let expectedDelta = newAttachment.content.lineHeight - oldAttachment.content.lineHeight
        XCTAssertGreaterThan(expectedDelta, 100)
        let anchorAfter = try fragmentFrame(harness.session, anchorID)
        let imgFragAfter = try fragmentFrame(harness.session, "imgTop")
        let screenYAfter = anchorAfter.minY - harness.view.contentOffset.y
        // TextKit 2 may hold one paragraph between the image and the viewport as an estimate, which
        // leaves out its paragraph spacing and leading. The offset follows the anchor's measured movement (asserted
        // below to half a point), so it may differ from the image's growth by that one spacing.
        let body = DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: harness.view.traitCollection)
        let estimateSlack =
            EditorBlockMetrics.blockSpacing
            + EditorBlockMetrics.leading(for: body, multiple: EditorBlockMetrics.bodyLineHeightMultiple) + 0.5
        XCTAssertEqual(
            harness.view.contentOffset.y, offsetBefore + expectedDelta, accuracy: estimateSlack,
            "imgFragAfter=\(imgFragAfter) anchorBefore=\(anchorBefore) anchorAfter=\(anchorAfter) oldLH=\(oldAttachment.content.lineHeight) newLH=\(newAttachment.content.lineHeight) contentSize=\(harness.view.contentSize)"
        )
        XCTAssertEqual(screenYAfter, screenYBefore, accuracy: 0.5, "visible content stayed anchored")
        assertS2Consistent(harness.session)
        try await assertConsistent(harness, localCommands: 0)
        XCTAssertEqual(try journalCount(harness), 0)
    }

    /// Returns the first laid-out block visible in the viewport (its bottom lies
    /// below the visible top edge), along with its frame in text-view coordinates.
    private func firstVisibleBlock(_ session: NativeEditorSession) throws -> (id: String, frame: CGRect) {
        let view = session.textView
        let layout = try XCTUnwrap(view.textLayoutManager)
        layout.textViewportLayoutController.layoutViewport()
        let viewport = try XCTUnwrap(layout.textViewportLayoutController.viewportRange)
        let visibleMinY = view.bounds.minY + view.adjustedContentInset.top
        var found: (String, CGRect)?
        layout.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else {
                return false
            }
            let frame = fragment.layoutFragmentFrame
            guard frame.height > 0, frame.maxY + view.textContainerInset.top > visibleMinY else { return true }
            if let blockID = (fragment as? NativeBlockFragment)?.blockID {
                found = (
                    blockID,
                    frame.offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
                )
                return false
            }
            return true
        }
        return try XCTUnwrap(found, "viewport has a laid-out visible block")
    }

    /// (1) In a long document scrolled far past unlaid-out image cards
    /// (`height == 0`, alongside an earlier laid-out card), finishing their
    /// loads must capture the viewport anchor without needing cached off-screen
    /// fragments and keep the first visible block anchored within 0.5 pt.
    func testFarAboveEvictedImageAspectChangeKeepsFirstVisibleBlockAnchored() async throws {
        let topURL = "\(Self.origin)/media/top-laid-out.png"
        let farURL = "\(Self.origin)/media/far-evicted-a.png"
        let soloURL = "\(Self.origin)/media/far-evicted-b.png"
        var docBlocks: [BlockNoteBlock] = [image("imgTop", url: topURL)]
        for index in 0..<5_000 {
            if index == 100 {
                docBlocks.append(image("imgFar", url: farURL))
            }
            if index == 200 {
                docBlocks.append(image("imgSolo", url: soloURL))
            }
            docBlocks.append(
                paragraph(
                    "p\(index)",
                    "Paragraph \(index) with enough text to wrap across lines for realistic long-document layout."))
        }
        let harness = try await makeHarness(docBlocks)
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        var gates: [String: FetchGate] = [:]
        harness.view.blockControls.images = loader(log) { url in
            let gate = gates[url.absoluteString] ?? FetchGate()
            gates[url.absoluteString] = gate
            gate.started = true
            return try await withCheckedThrowingContinuation { continuation in
                gate.continuation = continuation
            }
        }
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 300)
        defer { window.isHidden = true }
        await waitUntil { gates[topURL]?.started == true }
        let topView = try XCTUnwrap(realized(harness.session, "imgTop"))

        // Scroll deep into the 5,000-block document so `imgTop` was laid out at
        // the top while `imgFar` and `imgSolo` have no laid-out fragment (`height == 0`).
        let targetY = (harness.view.contentSize.height - harness.view.bounds.height) * 0.8
        harness.view.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        harness.view.layoutIfNeeded()

        // Verify the viewport starts far past `imgFar` and `imgSolo` without
        // calling `textLayoutFragment(for:)` on them (which would instantiate and
        // prime off-screen fragments in `NSTextLayoutManager` before the refresh).
        let layout = try XCTUnwrap(harness.view.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        let viewport = try XCTUnwrap(layout.textViewportLayoutController.viewportRange)
        let viewportStart = content.offset(from: content.documentRange.location, to: viewport.location)
        let soloEntry = try XCTUnwrap(harness.session.surface.rangeIndex.entry(for: "imgSolo"))
        XCTAssertGreaterThan(viewportStart, soloEntry.range.location + 1_000)

        let oldFarAttachment = try attachment(harness.session, "imgFar")
        let firstBefore = try firstVisibleBlock(harness.session)
        let screenYBefore = firstBefore.frame.minY - harness.view.contentOffset.y

        // First, verify a solo unlaid-out image (`imgSolo`, never laid out so
        // `height == 0`) still produces a scroll anchor and compensates offset.
        let soloTask = Task {
            await harness.view.blockControls.images?.loadIfNeeded(URL(string: soloURL)!)
        }
        await waitUntil { gates[soloURL]?.started == true }
        gates[soloURL]?.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        _ = await soloTask.value
        harness.view.blockControls.noteMediaAspectRatioLoaded(for: soloURL)
        let soloAnchor = harness.view.blockControls.prepareAspectRatioRefresh()
        XCTAssertNotNil(soloAnchor, "unlaid-out above-viewport image edit must still produce a scroll anchor")
        harness.view.blockControls.completeAspectRatioRefresh(soloAnchor)
        layout.textViewportLayoutController.layoutViewport()
        let soloAfter = try fragmentFrame(harness.session, firstBefore.id)
        XCTAssertEqual(soloAfter.minY - harness.view.contentOffset.y, screenYBefore, accuracy: 0.5)

        // Then coalesce `imgFar` + `imgTop` into a full windowed `layoutIfNeeded()` pass.
        let farTask = Task {
            await harness.view.blockControls.images?.loadIfNeeded(URL(string: farURL)!)
        }
        await waitUntil { gates[farURL]?.started == true }
        gates[farURL]?.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        _ = await farTask.value
        gates[topURL]?.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        await topView.loadTask?.value
        harness.view.layoutIfNeeded()

        let newFarAttachment = try attachment(harness.session, "imgFar")
        XCTAssertGreaterThan(newFarAttachment.content.lineHeight - oldFarAttachment.content.lineHeight, 100)
        layout.textViewportLayoutController.layoutViewport()
        let firstAfter = try fragmentFrame(harness.session, firstBefore.id)
        let screenYAfter = firstAfter.minY - harness.view.contentOffset.y
        XCTAssertGreaterThan(firstAfter.height, 0, "anchor fragment remains laid out")
        XCTAssertEqual(
            screenYAfter, screenYBefore, accuracy: 0.5,
            "first visible block \(firstBefore.id) must stay anchored when unlaid-out far-above image resizes")
    }

    /// (2) When a storage edit invalidates layout so the captured anchor
    /// fragment is not laid out until TextKit 2's viewport is relocated to it,
    /// `completeAspectRatioRefresh` relocates the viewport instead of reading
    /// `minY == 0` and jumping `contentOffset` toward the top.
    func testCompleteAspectRatioRefreshRelocatesUnlaidOutAnchorWithoutJumpingToTop() async throws {
        let url = "\(Self.origin)/media/relocate-top.png"
        var docBlocks: [BlockNoteBlock] = [image("imgTop", url: url)]
        for index in 0..<5_000 {
            docBlocks.append(
                paragraph(
                    "p\(index)",
                    "Paragraph \(index) with enough text to wrap across lines for realistic long-document layout."))
        }
        let harness = try await makeHarness(docBlocks)
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let imgLoader = loader(log, data: testPNGData(width: 200, height: 400))
        harness.view.blockControls.images = imgLoader
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 400)
        defer { window.isHidden = true }

        // Scroll deep into the 5,000-block document, capture the first visible block.
        let targetY = (harness.view.contentSize.height - harness.view.bounds.height) * 0.8
        harness.view.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        harness.view.layoutIfNeeded()

        let offsetBefore = harness.view.contentOffset.y
        XCTAssertGreaterThan(offsetBefore, 5_000, "precondition: scrolled deep into the document")
        let firstBefore = try firstVisibleBlock(harness.session)
        let anchorEntry = try XCTUnwrap(harness.session.surface.rangeIndex.entry(for: firstBefore.id))
        let anchor = NativeBlockControls.AspectRatioScrollAnchor(
            location: anchorEntry.range.location,
            minY: firstBefore.frame.minY - harness.view.textContainerInset.top,
            offsetBefore: offsetBefore)
        let screenYBefore = firstBefore.frame.minY - offsetBefore

        // Apply the above-viewport storage edit and invalidate layout so the
        // anchor fragment is not laid out until relocated.
        _ = await imgLoader.loadIfNeeded(URL(string: url)!)
        harness.session.surface.refreshAttachmentGeometry()

        let layout = try XCTUnwrap(harness.view.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        let anchorLoc = try XCTUnwrap(
            content.location(content.documentRange.location, offsetBy: anchor.location))
        // Force an unlaid-out anchor fragment (as happens when TextKit 2's
        // post-edit re-estimated viewport misses the anchor).
        layout.invalidateLayout(for: layout.documentRange)
        harness.view.setContentOffset(.zero, animated: false)
        _ = layout.textViewportLayoutController.relocateViewport(to: content.documentRange.location)
        layout.textViewportLayoutController.layoutViewport()
        // Restore contentOffset back near where we were without laying out anchor.
        harness.view.contentOffset.y = offsetBefore
        XCTAssertEqual(layout.textLayoutFragment(for: anchorLoc)?.state, NSTextLayoutFragment.State.none)

        harness.view.blockControls.completeAspectRatioRefresh(anchor)
        let postFrag = layout.textLayoutFragment(for: anchorLoc)

        XCTAssertGreaterThan(
            harness.view.contentOffset.y, offsetBefore * 0.5,
            "contentOffset must not jump toward the top when anchor needed relocation")
        XCTAssertEqual(postFrag?.state, .layoutAvailable, "anchor fragment must be laid out")
        let anchorFrameAfter = try fragmentFrame(harness.session, firstBefore.id)
        let screenYAfter = anchorFrameAfter.minY - harness.view.contentOffset.y
        XCTAssertEqual(screenYAfter, screenYBefore, accuracy: 0.5)
    }

    /// (3) When scrolled down so an image card lies inside the viewport (not
    /// above the first visible block), finishing its load still grows the card
    /// downward in place without shifting `contentOffset`.
    func testScrolledInViewportImageStillGrowsNormallyWithoutShiftingOffset() async throws {
        let url = "\(Self.origin)/media/in-viewport.png"
        var docBlocks: [BlockNoteBlock] = []
        for index in 0..<25 {
            docBlocks.append(paragraph("before\(index)", "Before paragraph \(index) with steady text."))
        }
        docBlocks.append(image("imgMid", url: url))
        for index in 0..<25 {
            docBlocks.append(paragraph("after\(index)", "After paragraph \(index) with steady text."))
        }
        let harness = try await makeHarness(docBlocks)
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let gate = FetchGate()
        harness.view.blockControls.images = loader(log) { _ in
            gate.started = true
            return try await withCheckedThrowingContinuation { continuation in
                gate.continuation = continuation
            }
        }
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 500)
        defer { window.isHidden = true }

        // Scroll down so `before22` is at the top of the viewport and `imgMid`
        // plus `after0` sit inside the visible viewport.
        XCTAssertTrue(harness.view.scroll(toBlock: "before22", surface: harness.session.surface))
        harness.view.layoutIfNeeded()
        await waitUntil { gate.started }

        let offsetBefore = harness.view.contentOffset.y
        XCTAssertGreaterThan(offsetBefore, 0, "precondition: document is scrolled")
        let oldAttachment = try attachment(harness.session, "imgMid")
        let midView = try XCTUnwrap(realized(harness.session, "imgMid"))
        let belowBefore = try fragmentFrame(harness.session, "after0")

        gate.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        await midView.loadTask?.value
        harness.view.layoutIfNeeded()

        let newAttachment = try attachment(harness.session, "imgMid")
        let expectedDelta = newAttachment.content.lineHeight - oldAttachment.content.lineHeight
        XCTAssertGreaterThan(expectedDelta, 100)
        XCTAssertEqual(
            harness.view.contentOffset.y, offsetBefore, accuracy: 0.5,
            "in-viewport image growth must not shift contentOffset")
        XCTAssertEqual(
            try fragmentFrame(harness.session, "after0").minY - belowBefore.minY,
            expectedDelta, accuracy: 0.5,
            "blocks below the in-viewport image shift down by the full height growth")
        assertS2Consistent(harness.session)
        try await assertConsistent(harness, localCommands: 0)
        XCTAssertEqual(try journalCount(harness), 0)
    }

    /// The document header scrolls inside `contentInset.top`: an image at the top
    /// of the screen under that inset is visible, so it grows in place.
    func testImageAtTheTopUnderAHeaderInsetGrowsWithoutShiftingOffset() async throws {
        let url = "\(Self.origin)/media/under-header.png"
        var docBlocks: [BlockNoteBlock] = []
        for index in 0..<25 {
            docBlocks.append(paragraph("before\(index)", "Before paragraph \(index) with steady text."))
        }
        docBlocks.append(image("imgTop", url: url))
        for index in 0..<25 {
            docBlocks.append(paragraph("after\(index)", "After paragraph \(index) with steady text."))
        }
        let harness = try await makeHarness(docBlocks)
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let gate = FetchGate()
        harness.view.blockControls.images = loader(log) { _ in
            gate.started = true
            return try await withCheckedThrowingContinuation { continuation in
                gate.continuation = continuation
            }
        }
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 500)
        defer { window.isHidden = true }
        harness.view.contentInset.top = 200

        XCTAssertTrue(harness.view.scroll(toBlock: "imgTop", surface: harness.session.surface))
        harness.view.layoutIfNeeded()
        let imageFrame = try fragmentFrame(harness.session, "imgTop")
        // The image's top edge at the top of the screen, fully visible, inside the header inset's height.
        harness.view.contentOffset.y = imageFrame.minY + harness.view.textContainerInset.top
        harness.view.layoutIfNeeded()
        await waitUntil { gate.started }

        let offsetBefore = harness.view.contentOffset.y
        XCTAssertLessThan(imageFrame.height, 200, "precondition: the image fits in the header inset's height")
        let oldAttachment = try attachment(harness.session, "imgTop")
        let topView = try XCTUnwrap(realized(harness.session, "imgTop"))

        gate.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        await topView.loadTask?.value
        harness.view.layoutIfNeeded()

        let newAttachment = try attachment(harness.session, "imgTop")
        XCTAssertGreaterThan(newAttachment.content.lineHeight - oldAttachment.content.lineHeight, 100)
        XCTAssertEqual(
            harness.view.contentOffset.y, offsetBefore, accuracy: 0.5,
            "a visible image under the header inset grows in place")
    }

    /// Multiple images finishing in the same session refresh accurately, never
    /// loop, and pre-cached ratios apply on `.insert` / `.replaceBlock` first frame.
    func testMultipleImageLoadsAndPreCachedPatchApplyFirstFrameHeight() async throws {
        let urlA = "\(Self.origin)/media/a.png"
        let urlB = "\(Self.origin)/media/b.png"
        let harness = try await makeHarness([
            paragraph("intro", "Start"),
            image("imgA", url: urlA),
            image("imgB", url: urlB),
        ])
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let imgLoader = loader(log, data: testPNGData(width: 400, height: 200))
        harness.view.blockControls.images = imgLoader
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 900)
        defer { window.isHidden = true }

        let viewA = try XCTUnwrap(realized(harness.session, "imgA"))
        let viewB = try XCTUnwrap(realized(harness.session, "imgB"))
        await viewA.loadTask?.value
        await viewB.loadTask?.value
        harness.view.layoutIfNeeded()

        let usable = harness.session.surface.attachmentGeometry.usableWidth
        let expectedHeight = ceil(usable / 2)
        XCTAssertEqual(try attachment(harness.session, "imgA").content.size.height, expectedHeight)
        XCTAssertEqual(try attachment(harness.session, "imgB").content.size.height, expectedHeight)
        XCTAssertEqual(Set(log.urls).count, 2)
        XCTAssertEqual(log.urls.count, 2, "each image fetched exactly once")
        assertS2Consistent(harness.session)

        // Pre-cached URL inserted or replaced via surface patch renders at its true height on the first frame.
        let inserted = BlockSnapshot(
            id: "imgC", node: "image", props: [], runs: [],
            preview: .image(url: urlA, alt: "", caption: "", previewWidth: nil))
        harness.session.surface.applyPatch(
            BlockPatch([.insert(after: "imgB", blocks: [inserted])], origin: .other))
        XCTAssertEqual(try attachment(harness.session, "imgC").content.size.height, expectedHeight)
        let placeholderD = BlockSnapshot(id: "imgD", node: "paragraph", props: [], runs: [])
        harness.session.surface.applyPatch(
            BlockPatch([.insert(after: "imgC", blocks: [placeholderD])], origin: .other))
        let replacedD = BlockSnapshot(
            id: "imgD", node: "image", props: [], runs: [],
            preview: .image(url: urlB, alt: "", caption: "", previewWidth: nil))
        harness.session.surface.applyPatch(
            BlockPatch([.replaceBlock(blockID: "imgD", block: replacedD)], origin: .other))
        XCTAssertEqual(try attachment(harness.session, "imgD").content.size.height, expectedHeight)
        XCTAssertEqual(try journalCount(harness), 0)
    }

    /// An image loading inside a column editor refreshes its card height and
    /// propagates the updated height to `ColumnTextContainer.contentSize`.
    func testImageLoadInsideColumnPropagatesHeightToColumnContainer() async throws {
        let stateData = try state(
            [paragraph("lead", "Lead")],
            inserting: [
                (
                    after: "lead",
                    node: .element(
                        "columnList", [("id", .string("cl"))],
                        [
                            .element(
                                "column", [("id", .string("c1")), ("width", .int(1))],
                                [
                                    container(
                                        "c1-p",
                                        .element(
                                            "paragraph", Self.paragraphProps.map { ($0.key, $0.value) },
                                            [.text("Column text")])),
                                    container(
                                        "c1-img",
                                        .element(
                                            "image",
                                            [
                                                ("backgroundColor", .string("default")), ("caption", .string("")),
                                                ("name", .string("col.png")), ("showPreview", .bool(true)),
                                                ("textAlignment", .string("left")),
                                                ("url", .string("\(Self.origin)/media/col.png")),
                                            ], [])),
                                ]),
                            .element(
                                "column", [("id", .string("c2")), ("width", .int(1))],
                                [
                                    container(
                                        "c2-p",
                                        .element(
                                            "paragraph", Self.paragraphProps.map { ($0.key, $0.value) },
                                            [.text("Right")]))
                                ]),
                        ])
                )
            ])
        let harness = try await makeHarness(state: stateData)
        addTeardownBlock { await harness.close() }
        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        addTeardownBlock { model.close() }
        await model.load()
        XCTAssertEqual(model.columns.count, 2)
        let column = model.columns[0]

        let log = FetchLog()
        let gate = FetchGate()
        column.textView.blockControls.images = loader(log) { _ in
            gate.started = true
            return try await withCheckedThrowingContinuation { continuation in
                gate.continuation = continuation
            }
        }
        column.textView.blockControls.serverOrigin = Self.origin

        let window = try makeTestWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        window.traitOverrides.horizontalSizeClass = .compact
        let containerView = ColumnTextContainer(frame: window.bounds)
        // Opening the keyboard would queue ahead of the image's load, for seconds on a busy runner.
        containerView.takesFocusOnOpen = false
        window.addSubview(containerView)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        containerView.show(
            model.columns.map(\.textView), widths: model.group?.columns.map { $0.width ?? 1 } ?? [], active: 0)
        await waitUntil(timeout: 10) {
            containerView.layoutIfNeeded()
            return gate.started
        }
        let initialAttachment = try attachment(column, "c1-img")
        let imgFrameBefore = try fragmentFrame(column, "c1-img")
        XCTAssertEqual(initialAttachment.content.size.height, NativeAttachmentLayout.placeholderImageHeight)
        let columnHeightBefore = column.textView.contentSize.height
        let containerHeightBefore = containerView.contentSize.height
        let view = try XCTUnwrap(realized(column, "c1-img"))

        // Tall 200x400 image expands card height from 160 to 640 (or box / 0.5).
        gate.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        await view.loadTask?.value
        for _ in 0..<3 {
            column.textView.layoutIfNeeded()
            containerView.layoutIfNeeded()
        }

        let updatedAttachment = try attachment(column, "c1-img")
        let expectedHeight = min(
            NativeAttachmentLayout.maxImageHeight,
            ceil(column.surface.attachmentGeometry.usableWidth / 0.5))
        XCTAssertEqual(updatedAttachment.content.size.height, expectedHeight)
        let delta = updatedAttachment.content.lineHeight - initialAttachment.content.lineHeight
        let imgFrameAfter = try fragmentFrame(column, "c1-img")
        XCTAssertGreaterThan(delta, 100)
        XCTAssertEqual(
            column.textView.contentSize.height, columnHeightBefore + delta, accuracy: 1,
            "before=\(columnHeightBefore) containerBefore=\(containerHeightBefore) imgFrameBefore=\(imgFrameBefore) imgFrameAfter=\(imgFrameAfter) attSize=\(updatedAttachment.content.size) bounds=\(column.textView.bounds) tcSize=\(column.textView.textContainer.size) c2=\(model.columns[1].textView.contentSize) storage=\(String(reflecting: column.textView.textStorage.string)) blocks=\(column.surface.blocks.map(\.id))"
        )
        XCTAssertEqual(containerView.contentSize.height, containerHeightBefore + delta, accuracy: 1)
        assertS2Consistent(column)
        try await assertConsistent(harness, localCommands: 0)
        XCTAssertEqual(try journalCount(harness), 0)
    }

    /// A root document ending in a placeholder (no trailing paragraph) must not
    /// inherit the attachment's `lineHeight` on TextKit 2's trailing empty line.
    func testRootEndingInPlaceholderDoesNotDoubleTrailingLineHeight() async throws {
        let harness = try await makeHarness([
            paragraph("lead", "Lead"),
            image("img", url: "\(Self.origin)/media/end.png"),
        ])
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let gate = FetchGate()
        harness.view.blockControls.images = loader(log) { _ in
            gate.started = true
            return try await withCheckedThrowingContinuation { continuation in
                gate.continuation = continuation
            }
        }
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 900)
        defer { window.isHidden = true }
        await waitUntil { gate.started }

        let initialAttachment = try attachment(harness.session, "img")
        let heightBefore = harness.view.contentSize.height
        let frameBefore = try fragmentFrame(harness.session, "img")
        XCTAssertLessThan(
            frameBefore.height, initialAttachment.content.lineHeight * 1.5,
            "trailing empty line must not inherit attachment lineHeight even before image load")
        if let contentStorage = harness.view.textLayoutManager?.textContentManager as? NSTextContentStorage {
            let leadRange = try XCTUnwrap(harness.session.surface.rangeIndex.entry(for: "lead")).range
            let imgRange = try XCTUnwrap(harness.session.surface.rangeIndex.entry(for: "img")).range
            XCTAssertNil(harness.view.blockControls.textContentStorage(contentStorage, textParagraphWith: leadRange))
            XCTAssertNotNil(harness.view.blockControls.textContentStorage(contentStorage, textParagraphWith: imgRange))
        }
        let view = try XCTUnwrap(realized(harness.session, "img"))

        gate.continuation?.resume(returning: testPNGData(width: 200, height: 400))
        await view.loadTask?.value
        harness.view.layoutIfNeeded()

        let updatedAttachment = try attachment(harness.session, "img")
        let frameAfter = try fragmentFrame(harness.session, "img")
        let delta = updatedAttachment.content.lineHeight - initialAttachment.content.lineHeight
        XCTAssertGreaterThan(delta, 100)
        XCTAssertEqual(frameAfter.height - frameBefore.height, delta, accuracy: 1)
        XCTAssertEqual(
            harness.view.contentSize.height, heightBefore + delta, accuracy: 1,
            "before=\(heightBefore) after=\(harness.view.contentSize.height) delta=\(delta) frameBefore=\(frameBefore) frameAfter=\(frameAfter)"
        )
        assertS2Consistent(harness.session)
        try await assertConsistent(harness, localCommands: 0)
    }

    /// `MarkdownImageView.matchesSession`: a loader of another server's
    /// session (a stale one after a server or account switch) neither shows
    /// its cached image nor requests one, and a tap-to-load does nothing.
    func testALoaderOfAnotherSessionShowsAndRequestsNothing() async throws {
        let url = "\(Self.origin)/media/photo.png"
        let harness = try await makeHarness([
            image("img", url: url), image("ext", url: "https://elsewhere.example/a.png"),
        ])
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        let images = loader(log)
        // The image is already decoded and cached in that loader's session.
        _ = await images.loadIfNeeded(URL(string: url)!)
        XCTAssertEqual(log.urls.count, 1)
        harness.view.blockControls.images = images
        harness.view.blockControls.serverOrigin = "https://other.example"
        let window = try host(harness.view)
        defer { window.isHidden = true }
        for id in ["img", "ext"] {
            let view = try XCTUnwrap(realized(harness.session, id))
            XCTAssertNil(view.loadTask, "\(id): no load is started")
            view.approveAndLoad()
            await view.loadTask?.value
            XCTAssertNil(view.imageView?.image, "\(id): no cached image is shown")
            XCTAssertNil(view.loadButton)
            XCTAssertEqual(view.imageStatus?.text, "Image available when online")
        }
        XCTAssertEqual(log.urls.count, 1, "no request under another session")
        XCTAssertNil(harness.session.surface.aspectRatio?(url), "nor its remembered ratio")
    }

    /// A theme change keeps a loaded image's card clear.
    func testThemeChangeKeepsALoadedImageClear() async throws {
        let harness = try await makeHarness([image("img", url: "\(Self.origin)/media/photo.png")])
        addTeardownBlock { await harness.close() }
        harness.view.blockControls.images = loader(FetchLog())
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let view = try XCTUnwrap(realized(harness.session, "img"))
        await view.loadTask?.value
        XCTAssertNotNil(view.imageView?.image)
        harness.view.blockControls.invalidateChrome()
        XCTAssertEqual(view.backgroundColor, .clear)
    }

    /// Offline, an uncached image issues no request and says so.
    func testOfflineImageIssuesNoRequest() async throws {
        let harness = try await makeHarness([image("img", url: "\(Self.origin)/media/photo.png")])
        addTeardownBlock { await harness.close() }
        let log = FetchLog()
        harness.view.blockControls.images = loader(log)
        harness.view.blockControls.serverOrigin = Self.origin
        harness.view.blockControls.isOffline = true
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let view = try XCTUnwrap(realized(harness.session, "img"))
        await view.loadTask?.value
        XCTAssertTrue(log.urls.isEmpty)
        XCTAssertEqual(view.imageStatus?.text, "Image available when online")
        XCTAssertEqual(view.accessibilityValue, "Image available when online")
    }

    /// No loader (a host without one): a placeholder, never a request.
    func testWithoutALoaderTheImageStaysAPlaceholder() async throws {
        let harness = try await makeHarness([image("img", url: "\(Self.origin)/media/photo.png")])
        addTeardownBlock { await harness.close() }
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let view = try XCTUnwrap(realized(harness.session, "img"))
        XCTAssertNil(view.loadTask)
        XCTAssertNil(view.imageView?.image)
    }

    // MARK: - Bounded realisation and no writes

    /// 5,000 mixed blocks with 200 previews: only the ones around the
    /// viewport are realised, at the top and after scrolling, and opening and
    /// scrolling write nothing.
    func testOnlyVisibleAttachmentsAreRealisedAt5000Blocks() async throws {
        var blocks: [BlockNoteBlock] = []
        var tables: [(after: String, node: XNode)] = []
        for index in 0..<4_800 {
            blocks.append(paragraph("p\(index)", "Paragraph \(index) with some words to wrap across the line."))
            guard index % 24 == 0 else { continue }
            switch index / 24 % 4 {
            case 0: blocks.append(image("img\(index)", url: "\(Self.origin)/media/\(index).png"))
            case 1: blocks.append(media("video", "vid\(index)", name: "\(index).mp4"))
            case 2: blocks.append(block("mathBlock", "math\(index)", text: "x^\(index)"))
            default:
                tables.append((after: "p\(index)", node: container("tbl\(index)", table([["a", "b"], ["c", "d"]]))))
            }
        }
        let harness = try await makeHarness(state: state(blocks, inserting: tables))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        XCTAssertEqual(session.surface.blocks.count, 5_000)
        XCTAssertEqual(session.surface.blocks.filter(AttributedDocumentProjection.isPlaceholder).count, 200)
        let log = FetchLog()
        harness.view.blockControls.images = loader(log)
        harness.view.blockControls.serverOrigin = Self.origin
        let window = try host(harness.view, height: 844)
        defer { window.isHidden = true }
        let controls = harness.view.blockControls!
        XCTAssertGreaterThan(controls.attachmentViewLoads, 0)
        XCTAssertLessThanOrEqual(controls.attachmentViewLoads, 12, "only the viewport's previews at the top")

        for fraction in [0.25, 0.5, 0.75, 0.999] {
            let target = (harness.view.contentSize.height - harness.view.bounds.height) * fraction
            harness.view.contentOffset = CGPoint(x: 0, y: target)
            harness.view.layoutIfNeeded()
            XCTAssertLessThanOrEqual(controls.visibleAttachmentViews.count, 12, "bounded at \(fraction)")
        }
        XCTAssertLessThanOrEqual(controls.attachmentViewLoads, 60, "never the 200 of the document")
        XCTAssertLessThanOrEqual(log.urls.count, 15, "only realised images load")
        XCTAssertTrue(harness.log.commands.isEmpty)
        XCTAssertEqual(try journalCount(harness), 0, "opening and scrolling write nothing")
        let failed = await harness.engine { $0.nativeWriteFailed }
        XCTAssertEqual(failed, false)
    }

    /// An empty table shows its cells, or the card would be a blank box. One with text needs no lines.
    func testOnlyAnEmptyTableDrawsLinesBetweenItsCells() async throws {
        let blank = Array(repeating: ["", "", ""], count: 2)
        let harness = try await makeHarness(
            state: state(
                [paragraph("intro", "Intro"), paragraph("next", "Next")],
                inserting: [
                    (after: "intro", node: container("new", table(blank))),
                    (after: "next", node: container("used", table([["A", ""], ["", ""]]))),
                ]))
        addTeardownBlock { await harness.close() }
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let new = try XCTUnwrap(realized(harness.session, "new"))
        XCTAssertEqual(new.cellLines.count, 2 * 2 + 1 * 3)
        window.layoutIfNeeded()
        XCTAssertTrue(new.cellLines.allSatisfy { $0.frame.width > 0 && $0.frame.height > 0 }, "laid out, not empty")
        XCTAssertTrue(new.cellLines.allSatisfy { ($0.backgroundColor?.cgColor.alpha ?? 0) > 0 }, "in a visible colour")
        let used = try XCTUnwrap(realized(harness.session, "used"))
        XCTAssertTrue(used.cellLines.isEmpty)
    }

    /// A peer's edit inside a table reaches the preview (one `.replaceBlock`).
    func testPeerTableEditRefreshesThePreview() async throws {
        let checkpoint = try state(
            [paragraph("intro", "Intro")], inserting: [(after: "intro", node: container("tbl", table([["A"], ["b"]])))])
        let harness = try await makeHarness(state: checkpoint)
        addTeardownBlock { await harness.close() }
        let peer = YDoc(clientID: 77, gc: true)
        defer { peer.destroy() }
        try peer.applyUpdate(YUpdateDecoder.decode(checkpoint))
        let root = try XCTUnwrap(peer.share[BlockNoteYjs.fragmentField])
        var text: YType?
        func find(_ type: YType) {
            for item in YBlockProjection.children(of: type, includeFormats: false) {
                guard case .type(let child) = item.content else { continue }
                if child.typeRef == .xmlText, YBlockProjection.textRuns(child)?.map(\.text).joined() == "b" {
                    text = child
                }
                find(child)
            }
        }
        find(root)
        try XCTUnwrap(text).insert(1, "eta", nil)
        try await harness.session.integrateServerState(YStateEncoder.encodeStateAsUpdate(peer))
        guard case .table(let cells, _, _) = try attachment(harness.session, "tbl").content.preview else {
            return XCTFail("still a table")
        }
        XCTAssertEqual(cells, [["A"], ["beta"]])
        XCTAssertTrue(harness.log.commands.isEmpty, "a peer's edit is not a local command")
    }

    // MARK: - VoiceOver

    func testVoiceOverLabels() async throws {
        let harness = try await makeHarness(state: everyFamily())
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let expected = [
            "img": "Image: A red flower", "vid": "Video: clip.mp4", "aud": "Audio: roar.mp3",
            "fil": "File: notes.txt", "doc": "PDF: paper.pdf", "tbl": "Table, 8 by 6", "cols": "Columns, 2",
            "math": "Math text", "diag": "Diagram text", "widget": "customWidget (preserved, not editable yet)",
        ]
        for (id, label) in expected {
            XCTAssertEqual(try attachment(session, id).content.label, label)
            let view = try XCTUnwrap(realized(session, id))
            XCTAssertTrue(view.isAccessibilityElement)
            XCTAssertEqual(view.accessibilityLabel, label)
        }
        let value = try XCTUnwrap(harness.view.accessibilityValue)
        XCTAssertFalse(value.contains(AttributedDocumentProjection.attachmentCharacter))
        XCTAssertTrue(value.contains("Intro paragraph\nImage: A red flower\nVideo: clip.mp4"))
        XCTAssertTrue(value.contains("Table, 8 by 6\nColumns, 2\n"))

        // Localized: the label follows the editor's labels.
        let french = Strings_fr.table
        var labels = session.surface.labels
        labels.table = french[.native_editor_table]!
        session.surface.updatePresentation(traits: session.surface.traits, labels: labels)
        XCTAssertEqual(try attachment(session, "tbl").content.label, "Tableau, 8 sur 6")
    }

    // MARK: - Cards as find reads them

    /// A card's entry carries its own words — a table's cells, a media or file block's name and
    /// caption — from the engine's list and from a one-shot reader's alike (both build the entry
    /// from the same snapshot), bounded as the preview is. A preserved card keeps its silence.
    func testACardsEntryCarriesItsWordsForFind() {
        func text(_ preview: NativeBlockPreview?, _ node: String) -> String {
            NativeNavigationEntry(
                BlockSnapshot(id: "b", node: node, props: [], runs: [], preview: preview), handle: nil
            ).text
        }
        XCTAssertEqual(
            text(.table(cells: [["Ada", "Engineer"]], rowCount: 1, columnCount: 2), "table"), "Ada\nEngineer")
        XCTAssertEqual(
            text(.file(node: "file", name: "notes.txt", url: "", caption: "Meeting notes"), "file"),
            "notes.txt\nMeeting notes")
        XCTAssertEqual(text(.file(node: "pdf", name: "paper.pdf", url: "", caption: ""), "pdf"), "paper.pdf")
        XCTAssertEqual(
            text(.video(url: "", label: "clip.mp4", caption: "Demo", previewWidth: nil), "video"), "clip.mp4\nDemo")
        XCTAssertEqual(text(.preserved(node: "widget", summary: "kept"), "widget"), "")
    }

    /// Find reaches into a table's cells and a file's name, and a match there scrolls to the card
    /// while its tint paints nothing: a card is one attachment character. Text still tints.
    func testFindReadsACardsWordsAndTintsNothingOnIt() async throws {
        let harness = try await makeHarness(state: everyFamily())
        addTeardownBlock { await harness.close() }
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let navigation = harness.session.navigation
        await navigation.refresh()

        func entry(_ blockID: String) throws -> NativeNavigationEntry {
            try XCTUnwrap(navigation.entries.values.first { $0.blockID == blockID })
        }
        let cells = try entry("tbl").text.split(separator: "\n")
        XCTAssertEqual(cells.prefix(5), ["H0", "H1", "H2", "H3", "H4"])
        XCTAssertTrue(cells.contains("r6c4"), "cells past the card's six rows of four")
        XCTAssertEqual(try entry("fil").text, "notes.txt")
        XCTAssertEqual(try entry("img").text, "A red flower", "an image reads its caption, else its name")

        let tableID = try XCTUnwrap(navigation.entries.first { $0.value.blockID == "tbl" }?.key)
        XCTAssertTrue(try entry("tbl").isCard)
        XCTAssertTrue(navigation.cardBlockIDs.contains(tableID))
        // Repeated cell text inside a table card stays one match, since nothing inside it can be marked.
        XCTAssertEqual(
            findMatches(in: navigation.blocks, query: "c1", cardBlockIDs: navigation.cardBlockIDs)
                .filter { $0.blockID == tableID }.count, 1)
        XCTAssertEqual(
            findMatches(in: navigation.blocks, query: "r2c1", cardBlockIDs: navigation.cardBlockIDs).map(\.blockID),
            [tableID])
        let fileID = try XCTUnwrap(navigation.entries.first { $0.value.blockID == "fil" }?.key)
        XCTAssertTrue(try entry("fil").isCard)
        XCTAssertEqual(
            findMatches(in: navigation.blocks, query: "notes", cardBlockIDs: navigation.cardBlockIDs).map(\.blockID),
            [fileID])

        // The match in the card scrolls there (the sheet's step) and marks nothing.
        navigation.showFindHighlights(
            FindHighlights(matches: [FindMatch(blockID: tableID, range: 0..<2)], currentIndex: 0))
        XCTAssertEqual(navigation.findHighlights, .empty, "no character range over an attachment")
        let introID = try XCTUnwrap(navigation.entries.first { $0.value.blockID == "intro" }?.key)
        XCTAssertFalse(try entry("intro").isCard)
        navigation.showFindHighlights(
            FindHighlights(matches: [FindMatch(blockID: introID, range: 0..<5)], currentIndex: 0))
        XCTAssertNotNil(navigation.findHighlights.currentRange, "a paragraph's match still tints")
    }

    /// A caption typed in the inspector shows: under an image as one footnote line inside the
    /// card, as a file card's subtitle, and on a video's pill only when it has one. VoiceOver
    /// keeps its wording and never says the caption twice.
    func testACaptionShowsUnderAnImageOnAFileCardAndOnlyOnACaptionedVideo() async throws {
        let captionedFile = block(
            "file", "cap",
            [
                ("backgroundColor", .string("default")), ("caption", .string("Meeting notes")),
                ("name", .string("notes.txt")), ("url", .string("\(Self.origin)/media/notes.txt")),
            ])
        let foreignFile = block(
            "file", "far",
            [
                ("backgroundColor", .string("default")), ("caption", .string("Meeting notes")),
                ("name", .string("notes.txt")), ("url", .string("https://elsewhere.test/notes.txt")),
            ])
        let captionedVideo = block(
            "video", "vcap",
            [
                ("backgroundColor", .string("default")), ("caption", .string("Demo clip")),
                ("name", .string("clip.mp4")), ("previewWidth", .undefined), ("showPreview", .bool(true)),
                ("textAlignment", .string("left")), ("url", .string("\(Self.origin)/media/clip.mp4")),
            ])
        let blocks = [
            image("img", url: "\(Self.origin)/media/photo.png", caption: "A red flower"), captionedFile,
            foreignFile, captionedVideo,
        ]
        let harness = try await makeHarness(state: try state(blocks))
        addTeardownBlock { await harness.close() }
        harness.view.blockControls.serverOrigin = Self.origin
        let session = harness.session
        let window = try host(harness.view)
        defer { window.isHidden = true }
        func texts(in view: UIView) -> [String] {
            var result: [String] = []
            var queue = view.subviews
            while let next = queue.popLast() {
                if let label = next as? UILabel, let text = label.text { result.append(text) }
                queue += next.subviews
            }
            return result
        }

        let image = try XCTUnwrap(realized(session, "img"))
        XCTAssertTrue(texts(in: image).contains("A red flower"), "the caption is under the picture")
        XCTAssertEqual(
            image.intrinsicContentSize.height,
            NativeAttachmentLayout.placeholderImageHeight + captionLine(session.surface.traits),
            "one footnote line, inside the card")
        XCTAssertEqual(image.accessibilityLabel, "Image: A red flower", "once, as it always said")

        let file = try XCTUnwrap(realized(session, "cap"))
        XCTAssertTrue(texts(in: file).contains("Meeting notes"), "the caption is the card's subtitle")
        XCTAssertEqual(file.accessibilityLabel, "File: notes.txt")
        XCTAssertTrue(
            texts(in: try XCTUnwrap(realized(session, "far"))).contains("elsewhere.test"),
            "a caption never hides where a tap goes")

        let video = try XCTUnwrap(realized(session, "vcap"))
        XCTAssertNotNil(video.videoCaptionPill)
        XCTAssertTrue(texts(in: video).contains("Demo clip"))
        XCTAssertEqual(video.accessibilityLabel, "Video: Demo clip", "the caption once, never twice")
        XCTAssertNil(try XCTUnwrap(realized(session, "img")).videoCaptionPill, "an image's pill is only a video's")
    }

    /// A video with no caption shows no pill, so its file name never reads as one.
    func testAVideoWithoutACaptionShowsNoPill() async throws {
        let harness = try await makeHarness(state: try state([media("video", "vid", name: "clip.mp4")]))
        addTeardownBlock { await harness.close() }
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let video = try XCTUnwrap(realized(harness.session, "vid"))
        XCTAssertNil(video.videoCaptionPill)
        XCTAssertEqual(video.accessibilityLabel, "Video: clip.mp4", "the name stays its VoiceOver name")
    }

    /// A narrowed picture keeps its own width, so the paragraph's alignment places the card — and
    /// with it the "..." button that sits on the card and the whole tap area.
    func testANarrowPictureKeepsItsOwnWidthForTheParagraphToPlace() throws {
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        func snapshot(_ preview: NativeBlockPreview, alignment: String?) -> BlockSnapshot {
            BlockSnapshot(
                id: "n", node: "image",
                props: alignment.map { [ProjectedProp(key: "textAlignment", value: .string($0))] } ?? [], runs: [],
                preview: preview)
        }
        func size(_ preview: NativeBlockPreview) -> CGSize {
            AttributedDocumentProjection.attachment(
                for: snapshot(preview, alignment: nil), traits: traits, labels: NativeEditorLabels(),
                geometry: NativeAttachmentGeometry(width: 360)
            ).content.size
        }
        let narrowImage = NativeBlockPreview.image(
            url: "https://example.test/a.png", alt: "", caption: "", previewWidth: 200)
        XCTAssertEqual(size(narrowImage).width, 200)
        XCTAssertEqual(size(narrowImage).height, NativeAttachmentLayout.placeholderImageHeight, "160 pt until it loads")
        XCTAssertEqual(
            size(.video(url: "https://example.test/a.mp4", label: "", caption: "", previewWidth: 120)).width, 160,
            "wide enough to say why no picture shows")
        XCTAssertEqual(
            NativeAttachmentLayout.imageWidth(previewWidth: 20, width: 360, traits: traits, isLoaded: true), 88,
            "the options button never covers a loaded picture's card")
        XCTAssertEqual(
            size(.image(url: "https://example.test/b.png", alt: "", caption: "", previewWidth: nil)).width, 360,
            "an unresized picture fills the column")

        // Centred, the attachment (and so the card's button and tap area) moves off the leading edge.
        let centred = AttributedDocumentProjection.attributedBlock(
            snapshot(narrowImage, alignment: "center"), traits: traits,
            geometry: NativeAttachmentGeometry(width: 360))
        let style = centred.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.alignment, .center)
        let attachment = centred.attribute(.attachment, at: 0, effectiveRange: nil) as? NativeBlockAttachment
        XCTAssertEqual(attachment?.content.size.width, 200, "less than the line, so alignment has room")
    }

    /// A card that says "Upload failed" opens its inspector, where Retry and Discard are, instead
    /// of the local file the upload never landed. It keeps that over Reading, where the
    /// card's activation routes through the same inspector.
    func testAFailedUploadsCardOpensItsInspector() async throws {
        let blocks = [paragraph("p", "Intro"), media("pdf", "up", name: "paper.pdf")]
        let harness = try await makeHarness(state: try state(blocks))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let controls = try XCTUnwrap(session.textView.blockControls)
        controls.serverOrigin = Self.origin
        var opened: [String] = []
        var shown: [NativeMediaTap] = []
        controls.onOpenMedia = { opened.append($0) }
        controls.onShowMedia = { tap, _ in shown.append(tap) }
        let window = try host(harness.view)
        defer { window.isHidden = true }
        let card = try XCTUnwrap(realized(session, "up"))

        controls.failedUploads = ["up"]
        XCTAssertTrue(card.accessibilityActivate())
        XCTAssertEqual(opened, ["up"], "the inspector offers Retry and Discard")
        XCTAssertTrue(shown.isEmpty, "never the local file")

        controls.failedUploads = []
        XCTAssertTrue(card.accessibilityActivate())
        XCTAssertEqual(opened, ["up"], "no second inspector")
        XCTAssertEqual(shown.count, 1, "without a failure the card previews its file")
    }

    // MARK: - Real capture

    /// The real test document (`.review/state.bin`, git-ignored): tables,
    /// media, math, columns and a diagram. Every block renders, scrolling end
    /// to end, without a crash.
    func testRealCaptureRendersEveryBlock() async throws {
        let review = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".review")
        guard let state = try? Data(contentsOf: review.appendingPathComponent("state.bin")) else {
            throw XCTSkip("no .review capture")
        }
        let session = try await NativeEditorSession.seed(state: state)
        addTeardownBlock { await session.close().value }
        let view = session.textView
        let window = try host(view, height: 844)
        defer { window.isHidden = true }
        var seen: Set<String> = []
        var offset: CGFloat = 0
        repeat {
            view.contentOffset = CGPoint(x: 0, y: offset)
            view.layoutIfNeeded()
            seen.formUnion(view.blockControls.visibleAttachmentViews.map(\.content.blockID))
            offset += 400
        } while offset < view.contentSize.height
        let previews = session.surface.blocks.filter(AttributedDocumentProjection.isPlaceholder)
        XCTAssertFalse(previews.isEmpty)
        XCTAssertEqual(Set(previews.map(\.id)), seen, "every preview block was realised")
        func preview(_ node: String) -> NativeBlockPreview? { previews.first { $0.node == node }?.preview }
        XCTAssertEqual(
            preview("table"),
            .table(
                cells: [["Name", "Role", "Status"], ["Ada", "Engineer", "Active"], ["Grace", "Admiral", "Retired"]],
                rowCount: 3, columnCount: 3))
        XCTAssertEqual(
            preview("columnList"),
            .columns(
                [
                    [.init(node: "paragraph", text: "Left column text")],
                    [.init(node: "paragraph", text: "Right column text"), .init(node: "image", text: "")],
                ], columnCount: 2))
        XCTAssertEqual(
            preview("diagram"), .source(node: "diagram", lines: ["graph TD", "    A[Start] --> B[Stop]"], lineCount: 2))
        XCTAssertEqual(
            preview("video"),
            .video(
                url: "https://interactive-examples.mdn.mozilla.net/media/cc0-videos/flower.mp4",
                label: "flower.mp4", caption: "",
                previewWidth: nil))
        let value = view.accessibilityValue ?? ""
        XCTAssertTrue(value.contains("Table, 3 by 3"))
        XCTAssertTrue(value.contains("Video: flower.mp4"))
        XCTAssertTrue(value.contains("Math"))
    }

    // MARK: - Upload progress bar

    /// A `.file` card shows a determinate `UIProgressView` inside its existing bottom padding and
    /// exposes a percentage `accessibilityValue` while uploading, without editing `NSTextStorage`
    /// or changing card height (S2 invariant), and restores its prior state on wait/fail/idle.
    func testUploadProgressBarAndAccessibilityValueWithoutRelayout() async throws {
        let foreign = block(
            "file", "ext",
            [
                ("backgroundColor", .string("default")), ("caption", .string("")), ("name", .string("spec.pdf")),
                ("url", .string("https://cdn.other.test/files/spec.pdf")),
            ])
        let emptyImage = block(
            "image", "up",
            [
                ("backgroundColor", .string("default")), ("caption", .string("")), ("name", .string("")),
                ("url", .string("")),
            ])
        let harness = try await makeHarness(state: try state([paragraph("p", "Intro"), emptyImage, foreign]))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let controls = try XCTUnwrap(session.textView.blockControls)
        controls.serverOrigin = Self.origin
        let window = try host(harness.view)
        defer { window.isHidden = true }

        let uploadingView = try XCTUnwrap(realized(session, "up"))
        let foreignView = try XCTUnwrap(realized(session, "ext"))
        let bar = try XCTUnwrap(uploadingView.uploadProgressView)
        let foreignBar = try XCTUnwrap(foreignView.uploadProgressView)
        let initialSize = uploadingView.intrinsicContentSize
        let initialStorage = NSAttributedString(attributedString: session.textView.textStorage)

        // Idle: progress bar hidden, foreign host preserved.
        XCTAssertTrue(bar.isHidden)
        XCTAssertEqual(bar.progress, 0)
        XCTAssertNil(uploadingView.accessibilityValue)
        XCTAssertTrue(foreignBar.isHidden)
        XCTAssertEqual(foreignView.accessibilityValue, "cdn.other.test")

        // Preparing (uploadingBlocks without progress yet): bar stays hidden.
        controls.uploadingBlocks = ["up", "ext"]
        XCTAssertTrue(bar.isHidden)
        XCTAssertNil(uploadingView.accessibilityValue)

        // Active upload with progress: bar visible, matching progress, VoiceOver percentage, zero relayout.
        controls.uploadProgress = ["up": 0.42, "ext": 0.75]
        XCTAssertFalse(bar.isHidden)
        XCTAssertEqual(bar.progress, 0.42, accuracy: 0.001)
        let expectedPercent = 0.42.formatted(.percent.precision(.fractionLength(0)))
        XCTAssertEqual(uploadingView.accessibilityValue, "\(controls.labels.mediaUploading), \(expectedPercent)")
        XCTAssertEqual(uploadingView.intrinsicContentSize, initialSize)
        XCTAssertTrue(session.textView.textStorage.isEqual(to: initialStorage), "progress must not edit textStorage")
        assertS2Consistent(session)

        // Theme tokens applied to progress bar.
        controls.theme = .paper
        uploadingView.applyTheme()
        XCTAssertEqual(bar.progressTintColor, controls.color(\.brandFill))
        XCTAssertEqual(bar.trackTintColor, controls.color(\.borderStrong))

        // Foreign file card temporarily shows progress and restores its host once cleared.
        XCTAssertFalse(foreignBar.isHidden)
        XCTAssertEqual(foreignBar.progress, 0.75, accuracy: 0.001)
        let foreignPercent = 0.75.formatted(.percent.precision(.fractionLength(0)))
        XCTAssertEqual(foreignView.accessibilityValue, "\(controls.labels.mediaUploading), \(foreignPercent)")

        // Waiting hides bar and restores base accessibilityValue.
        controls.waitingUploads = ["up", "ext"]
        XCTAssertTrue(bar.isHidden)
        XCTAssertEqual(bar.progress, 0)
        XCTAssertNil(uploadingView.accessibilityValue)
        XCTAssertTrue(foreignBar.isHidden)
        XCTAssertEqual(foreignView.accessibilityValue, "cdn.other.test")

        // Failed hides bar and restores base accessibilityValue.
        controls.waitingUploads = []
        controls.failedUploads = ["up"]
        XCTAssertTrue(bar.isHidden)
        XCTAssertNil(uploadingView.accessibilityValue)

        // Clearing back to idle hides bar and restores base accessibilityValue.
        controls.failedUploads = []
        controls.uploadingBlocks = []
        controls.uploadProgress = [:]
        XCTAssertTrue(bar.isHidden)
        XCTAssertTrue(foreignBar.isHidden)
        XCTAssertEqual(foreignView.accessibilityValue, "cdn.other.test")
        XCTAssertTrue(session.textView.textStorage.isEqual(to: initialStorage))
    }

    // MARK: - Back from a sheet

    /// A sheet over the page takes the keyboard with it: closing it hands the caret back while the
    /// document still types, and never takes focus for a page that cannot be typed.
    func testAClosedSheetGivesTheCaretBackWhileThePageStillTypes() async throws {
        let harness = try await makeHarness(state: try state([paragraph("p", "Text to type in")]))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let input = try XCTUnwrap(session.input)
        let window = try host(harness.view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        XCTAssertTrue(session.textView.becomeFirstResponder())
        // The link sheet is up: the page's text view is not first responder.
        _ = session.textView.resignFirstResponder()
        XCTAssertFalse(session.textView.isFirstResponder)

        input.restoreFocus()
        XCTAssertTrue(session.textView.isFirstResponder, "the caret and the keyboard come back")

        // Reading mode: the sheet's close takes nothing.
        _ = session.textView.resignFirstResponder()
        session.setEditing(false)
        input.restoreFocus()
        XCTAssertFalse(session.textView.isFirstResponder)
    }
}
