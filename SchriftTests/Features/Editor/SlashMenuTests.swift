import XCTest

@testable import Schrift
@testable import SchriftCore

final class SlashMenuTests: XCTestCase {
    func testSlashQueryDetectedOnParagraphsOnly() {
        XCTAssertEqual(slashQuery(text: "/", kind: .paragraph), "")
        XCTAssertEqual(slashQuery(text: "/head", kind: .paragraph), "head")
        XCTAssertNil(slashQuery(text: "/head", kind: .bulletItem))
        XCTAssertNil(slashQuery(text: "no slash", kind: .paragraph))
        XCTAssertNil(slashQuery(text: "middle / slash", kind: .paragraph))
        XCTAssertEqual(slashQuery(text: "/h1 Notes", kind: .paragraph, caret: 3), "h1")
        XCTAssertNil(slashQuery(text: "/h1 Notes", kind: .paragraph, caret: 5))
        XCTAssertNil(slashQuery(text: "/h1", kind: .paragraph, caret: 0))
        XCTAssertEqual(slashTokenLength(text: "/h1 Notes", kind: .paragraph, caret: 3), 3)
    }

    func testEmptyQueryReturnsAllItems() {
        XCTAssertEqual(filteredSlashItems(query: ""), allSlashMenuItems)
    }

    func testFilteringMatchesTitleSubstrings() {
        let items = filteredSlashItems(query: "heading")
        XCTAssertEqual(items.map(\.id), ["heading1", "heading2", "heading3"])
    }

    func testFilteringMatchesKeywordPrefixes() {
        XCTAssertEqual(filteredSlashItems(query: "h1").map(\.id), ["heading1"])
        XCTAssertTrue(filteredSlashItems(query: "todo").map(\.id).contains("checklist"))
        XCTAssertTrue(filteredSlashItems(query: "hr").map(\.id).contains("divider"))
    }

    func testFilteringIsCaseInsensitive() {
        XCTAssertEqual(filteredSlashItems(query: "HEAD").map(\.id), ["heading1", "heading2", "heading3"])
    }

    func testNoMatchesReturnsEmpty() {
        XCTAssertTrue(filteredSlashItems(query: "zzzz").isEmpty)
    }

    /// Offline withholds only what has nowhere to go. **File** still POSTs with no queue
    /// behind it; **Photo** is offered, because a queued photo is stored on the device and
    /// uploaded by the attachment replay.
    func testOfflineWithholdsOnlyTheFileItem() {
        let offline = filteredSlashItems(query: "", isOffline: true)

        XCTAssertFalse(offline.contains { $0.action == .insertAttachment })
        XCTAssertTrue(offline.contains { $0.action == .insertPhoto })
        XCTAssertEqual(offline.count, allSlashMenuItems.count - 1)
        XCTAssertEqual(
            allSlashMenuItems.filter { $0.action.requiresImmediateUpload }.count, 1,
            "file only — photo has a queue now")

        let online = filteredSlashItems(query: "", isOffline: false)
        XCTAssertTrue(online.contains { $0.action == .insertPhoto })
        XCTAssertTrue(online.contains { $0.action == .insertAttachment })
    }

    func testALocalDocumentWithholdsTheFileItemButOffersPhoto() {
        // A client-minted id has nothing to upload against — but a queued photo waits for the
        // document's own create and uploads after it, so it is offered.
        let local = filteredSlashItems(query: "", isLocalDocument: true)
        XCTAssertFalse(local.contains { $0.action == .insertAttachment })
        XCTAssertTrue(local.contains { $0.action == .insertPhoto })
    }

    /// The gate applies to a search that names it too, not just the unfiltered list.
    func testPhotoIsFoundByAMatchingQueryEvenOffline() {
        XCTAssertEqual(filteredSlashItems(query: "photo", isOffline: true).map(\.id), ["photo"])
        XCTAssertTrue(filteredSlashItems(query: "file", isOffline: true).isEmpty)
    }

    func testTheFileItemMatchesTheWordsSomeoneWouldType() {
        for query in ["file", "attach", "pdf", "doc", "upload"] {
            XCTAssertTrue(
                filteredSlashItems(query: query).contains { $0.action == .insertAttachment },
                "\(query) should surface the File item")
        }
    }

    // MARK: - Actions

    func testPhotoItemMatchesImageKeywords() {
        for query in ["photo", "ima", "picture", "img"] {
            XCTAssertTrue(
                filteredSlashItems(query: query).contains { $0.action == .insertPhoto },
                "Expected the photo item to match \"\(query)\"")
        }
    }

    /// The view is what `EditorView` hands `isOffline` / `isLocalDocument` to; the pure filter being
    /// right is not enough if the view forgets to pass them.
    @MainActor
    func testTheMenuViewWithholdsFileOfflineAndOnALocalDocumentOnly() {
        func ids(isOffline: Bool, isLocalDocument: Bool) -> [String] {
            SlashMenuView(query: "", isOffline: isOffline, isLocalDocument: isLocalDocument, onSelect: { _ in }).items
                .map(\.id)
        }
        XCTAssertFalse(ids(isOffline: true, isLocalDocument: false).contains("file"))
        XCTAssertFalse(ids(isOffline: false, isLocalDocument: true).contains("file"))
        XCTAssertTrue(ids(isOffline: false, isLocalDocument: false).contains("file"))
        XCTAssertTrue(ids(isOffline: true, isLocalDocument: true).contains("photo"))
    }

    /// B7: the web's Table item, offered by the native editor's menu only.
    @MainActor
    func testTheTableItemIsOfferedAndFoundByItsKeywords() {
        XCTAssertEqual(tableSlashItem.action, .table)
        XCTAssertEqual(tableSlashItem.titleKey, .editor_slash_table)
        XCTAssertFalse(tableSlashItem.action.requiresImmediateUpload)
        XCTAssertTrue(NativeInputCoordinator.slashItems.contains(tableSlashItem), "the native menu offers it")
        XCTAssertFalse(allSlashMenuItems.contains(tableSlashItem), "native-only item stays off the classic menu")

        for query in ["table", "tab", "grid", "cell", "spreadsheet", "t"] {
            XCTAssertTrue(
                filteredSlashItems(query: query, items: NativeInputCoordinator.slashItems)
                    .contains { $0.action == .table },
                "\(query) should surface the Table item")
        }
        // Offline keeps it: it writes to the replica and uploads nothing.
        XCTAssertTrue(filteredSlashItems(query: "", isOffline: true, items: [tableSlashItem]).contains(tableSlashItem))
    }

    func testLinkPageSlashItemMatchesExpectedKeywordsWithoutImmediateUpload() {
        XCTAssertFalse(linkPageSlashItem.action.requiresImmediateUpload)
        XCTAssertEqual(linkPageSlashItem.action, .linkPage)
        XCTAssertEqual(linkPageSlashItem.titleKey, .editor_slash_link_page)
        XCTAssertFalse(allSlashMenuItems.contains(linkPageSlashItem), "native-only item stays off the classic menu")

        let menuWithLinkPage = allSlashMenuItems + [linkPageSlashItem]
        for query in ["link", "page", "doc", "interlinking", "anchor", "a"] {
            let matched = filteredSlashItems(query: query, items: menuWithLinkPage)
            XCTAssertTrue(
                matched.contains { $0.action == .linkPage },
                "\(query) should surface the Link a page item")
        }
    }

    func testFilteringMatchesLocalizedTitlesIgnoringCaseAndDiacritics() {
        let french = filteredSlashItems(query: "liste a puces") { Strings_fr.table[$0] }
        XCTAssertEqual(french.map(\.id), ["bullet"])

        let frenchHeadings = filteredSlashItems(query: "TITRE") { Strings_fr.table[$0] }
        XCTAssertEqual(frenchHeadings.map(\.id), ["heading1", "heading2", "heading3"])

        let germanHeadings = filteredSlashItems(query: "uberschrift") { Strings_de.table[$0] }
        XCTAssertEqual(germanHeadings.map(\.id), ["heading1", "heading2", "heading3"])

        // English titles and keywords continue to match even when a localized table is supplied.
        let englishKeyword = filteredSlashItems(query: "h1") { Strings_fr.table[$0] }
        XCTAssertEqual(englishKeyword.map(\.id), ["heading1"])
    }

    @MainActor
    func testSlashMenuVoiceOverAnnouncementOnOpenAndEmptyFilter() {
        XCTAssertEqual(
            SlashMenuView.announcement(
                title: "Block type menu", empty: "No matching block types", isEmpty: false, opening: true),
            "Block type menu")
        XCTAssertEqual(
            SlashMenuView.announcement(
                title: "Block type menu", empty: "No matching block types", isEmpty: true, opening: false),
            "No matching block types")
        XCTAssertNil(
            SlashMenuView.announcement(
                title: "Block type menu", empty: "No matching block types", isEmpty: true, opening: true))
        XCTAssertNil(
            SlashMenuView.announcement(
                title: "Block type menu", empty: "No matching block types", isEmpty: false, opening: false))
    }
}
